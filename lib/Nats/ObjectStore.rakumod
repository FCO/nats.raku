use JSON::Fast;
use Nats::Bucket;
use Nats::Error;
use Nats::Crypto;
use Nats::JetStream;
unit class Nats::ObjectStore does Nats::Bucket;

method ^parameterize(Mu \type, |c) { bucket-type type, |c }

class Info {
    has Str  $.name is required;
    has Str  $.bucket;
    has Str  $.nuid;
    has UInt $.size    = 0;
    has UInt $.chunks  = 0;
    has Str  $.digest;
    has Bool $.deleted = False;
    has Str  $.description;
    has      %.headers;
    has      %.metadata;
    has      %.options;
    has      $.mtime;

    method link { %!options<link> }

    method to-json {
        to-json :!pretty, %(
            :$!name, :$!bucket, :$!nuid, :$!size, :$!chunks, :%!options, :mtime<0001-01-01T00:00:00Z>,
            |(:$!digest      if $!digest),
            |(:$!description if $!description),
            |(:$!deleted     if $!deleted),
            |(:%!headers     if %!headers),
            |(:%!metadata    if %!metadata),
        )
    }
}

has Str  $.description;
has Real $.ttl;
has Int  $.max-bytes;
has Str  $.storage      = 'file';
has Int  $.num-replicas;
has Bool $.compression  = False;
has      %.metadata;
has      %.placement;
has UInt $.chunk-size   = 128 * 1024;

method build-stream(*%pars) {
    die Nats::Error.new: :message("Invalid bucket name: '$!bucket'") unless $!bucket ~~ /^ <[\w-]>+ $/;
    $.nats.stream: "OBJ_$!bucket", "\$O.$!bucket.C.>", "\$O.$!bucket.M.>", :!creates,
        :$!description, :$!max-bytes, :$!storage, :$!num-replicas, :%!metadata, :%!placement,
        :max-age($!ttl), :discard<new>, :allow-direct, :allow-rollup-hdrs,
        |(:compression<s2> if $!compression), |%pars
}

# Emit the store when it's done
method create  { $.stream.create.map: { self } }
method update  { $.stream.update.map: { self } }
method destroy { $.stream.delete }

# Nothing can be changed after it
method seal { self.build-stream(:sealed).update.map: { self } }

method !meta(Str $name)   { "\$O.{ $!bucket }.M.{ base64url $name.encode }" }
method !chunks(Str $nuid) { "\$O.$!bucket.C.$nuid" }

# The information about an object, or Nil if it doesn't exist
method info(Str $name, Bool :$show-deleted = False) {
    my $msg = await $.stream.msg: :last(self!meta: $name);
    CATCH { when Nats::Error::API { return Nil if .code == 404; .rethrow } }
    my $info = Info.new: |$msg.json, :mtime(DateTime.new: $msg.header: "Nats-Time-Stamp");
    $show-deleted || !$info.deleted ?? $info !! Nil
}

method !publish(Info $info) {
    await $.nats.publish: self!meta($info.name), $info.to-json, :rollup<sub>, :ack;
    $info
}

# The content can be a Str, a Blob, a file (IO::Path or IO::Handle) or a Supply of Blobs
multi method put(IO::Path $file, |c) { self.put: $file.basename, $file, |c }

multi method put(Str $name, $content, UInt :$chunk-size = $!chunk-size, *%meta) {
    die Nats::Error.new: :message("An object needs a name") unless $name;
    my $old     = self.info: $name;
    my $nuid    = $.nats.unique-id;
    my $sha     = Nats::Crypto::SHA256.new;
    my $buffer  = Buf.new;
    my ($size, $chunks) = 0, 0;
    my @acks;

    sub send(Blob $chunk) {
        $sha.add: $chunk;
        $size += $chunk.bytes;
        $chunks++;
        @acks.push: $.nats.publish(self!chunks($nuid), $chunk, :ack, :30timeout).Promise;
        # On older Rakudos an await inside of a react can wait forever
        .result for @acks >= 16 ?? @acks.splice !! ();
    }

    react whenever blobs $content, $chunk-size -> $blob {
        $buffer.append: $blob;
        while $buffer.elems >= $chunk-size {
            send $buffer.subbuf: 0, $chunk-size;
            $buffer .= subbuf: $chunk-size;
        }
    }
    send $buffer if $buffer;
    await @acks;

    my $info = self!publish: Info.new:
        :$name, :$!bucket, :$nuid, :$size, :$chunks, |%meta, :mtime(DateTime.now),
        :digest("SHA-256={ base64url $sha.digest }"), :options{ :max_chunk_size($chunk-size) };
    await $.stream.purge: :filter(self!chunks: .nuid) with $old;
    return $info;

    # Don't leave an incomplete object behind
    CATCH { default { try { await $.stream.purge: :filter(self!chunks: $nuid) }; .rethrow } }
}

multi blobs(Supply $_, $)            { $_ }
multi blobs(Blob $_, $)              { Supply.from-list: ($_,) }
multi blobs(IO::Handle $_, $size)    { .encoding: Nil; .Supply: :$size }
multi blobs(IO::Path $_, $size)      { .open(:bin).Supply: :$size }
multi blobs(Str() $_, $)             { Supply.from-list: (.encode,) }

# The content, as a Supply of Blobs. Quits if what arrived isn't what was stored
method get(Str $name --> Supply) {
    my $info = self.info($name) // die Nats::Error.new: :message("Object not found: '$name'");
    with $info.link {
        die Nats::Error.new: :message("'$name' is a link to a bucket") without .<name>;
        return (.<bucket> eq $!bucket ?? self !! $.nats.object-store: .<bucket>).get: .<name>
    }
    supply {
        my $sha  = Nats::Crypto::SHA256.new;
        my $size = 0;
        sub check {
            die Nats::Error.new: :message("The content of '$name' is corrupted")
                unless $size == $info.size && "SHA-256={ base64url $sha.digest }".subst("=", :g) eq $info.digest.subst: "=", :g;
        }
        if $info.size {
            whenever $.stream.stored: :filter-subject(self!chunks: $info.nuid) {
                $sha.add: .data;
                $size += .data.bytes;
                .data.&emit;
                LAST check;
            }
        }
    }
}

method slurp(Str $name, Bool :$bin = False) {
    my $content = [~] Buf.new, |self.get($name).list;
    $bin ?? $content !! $content.decode
}

# Writes the content on a file
method download(Str $name, IO() $file = $name.IO) {
    # Before opening the file, it may not exist
    my $content = self.get: $name;
    my $handle  = $file.open: :w, :bin;
    LEAVE .close with $handle;
    react whenever $content { $handle.write: $_ }
    $file
}

method delete(Str $name) {
    my $info = self.info($name) // die Nats::Error.new: :message("Object not found: '$name'");
    self!publish: Info.new: :$name, :$!bucket, :nuid($info.nuid), :deleted, :options($info.options);
    await $.stream.purge: :filter(self!chunks: $info.nuid)
}

# Changes the :name, :description, :headers or :metadata
method update-info(Str $name, *%changes) {
    my $info = self.info($name) // die Nats::Error.new: :message("Object not found: '$name'");
    my $new  = $info.clone: |%changes;
    if $new.name ne $name {
        die Nats::Error.new: :message("There is already an object called '{ $new.name }'") if self.info: $new.name;
        self!publish: $new;
        await $.stream.purge: :filter(self!meta: $name);
        return $new
    }
    self!publish: $new
}

# To another object or to a whole store
multi method link(Str $name, Info $object) {
    die Nats::Error.new: :message("Can't link to a deleted object or to another link") if $object.deleted || $object.link;
    self!link: $name, { :bucket($object.bucket), :name($object.name) }
}

multi method link(Str $name, Nats::ObjectStore $store) { self!link: $name, { :bucket($store.bucket) } }

method !link(Str $name, %link) {
    die Nats::Error.new: :message("There is already an object called '$name'") if .defined && !.link given self.info: $name;
    self!publish: Info.new: :$name, :$!bucket, :nuid($.nats.unique-id), :options{ :%link }
}

method !info($msg) { Info.new: |$msg.json, :mtime($msg.metadata<time>) }

# The information of all the objects
method list(Bool :$show-deleted = False) {
    $.stream.stored(:filter-subject("\$O.$!bucket.M.>"), :deliver-policy<last_per_subject>)
        .map({ self!info: $_ }).grep({ $show-deleted || !.deleted }).list
}

method keys { self.list.map: *.name }

# The objects are only downloaded when they are used
method pairs    { $.keys.map: { $_ => self{$_} } }
method kv       { $.pairs.map: { |.kv } }
method values   { $.pairs.map: *.value }
method iterator { $.pairs.iterator }
method elems    { $.keys.elems }

# The information of all the objects, and each one of its changes from now on
method supply(Bool :$updates-only = False --> Supply) {
    $.stream.supply(:filter-subject("\$O.$!bucket.M.>"), :deliver-policy($updates-only ?? "new" !! "last_per_subject"))
        .map: { self!info: $_ }
}

method Supply { $.supply }

# The adverbs are the options of slurp and put: $store<name>:!bin
method adverbs { <bin chunk-size description headers metadata> }

method AT-KEY($name, Bool :$bin = True) { self.EXISTS-KEY($name) ?? self.slurp(~$name, :$bin) !! Nil }
method EXISTS-KEY($name)                { self.info(~$name).defined }
multi method ASSIGN-KEY($name, $content, |c)  { self.put: ~$name, $content, |c; $content }
method DELETE-KEY($name)                { self.delete: ~$name }
