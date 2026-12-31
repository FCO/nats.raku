use JSON::Fast;
use Nats::Adverbs;
use Nats::Error;
use Nats::JetStream;
unit class Nats::KV does Nats::Adverbs does Iterable;

# A value of a key in a moment
class Entry {
    has Str      $.bucket;
    has Str      $.key;
    has          $!msg is built handles <payload data json>;
    has UInt     $.revision;
    has DateTime $.created;
    has UInt     $.pending;
    has Str      $.operation = $!msg.header("KV-Operation") // do given $!msg.header: "Nats-Marker-Reason" {
        when "MaxAge" | "Purge" { "PURGE" }
        when "Remove"           { "DEL"   }
        default                 { "PUT"   }
    }

    method value   { $.payload }
    method deleted { $!operation ne "PUT" }
    method Str     { $.payload }
}

has $.nats is required;
has Str    $.bucket is required;
has Str    $.description;
has UInt   $.history     = 1;
has Real   $.ttl;
has Real   $.limit-marker-ttl;
has Int    $.max-value-size;
has Int    $.max-bytes;
has Str    $.storage     = 'file';
has Int    $.num-replicas;
has Bool   $.compression = False;
has        %.metadata;
has        %.placement;
has        %.republish;
has        %.mirror;
has        @.sources;
has        $.stream      = self!build-stream;
has Str    $!prefix      = "\$KV.{ (%!mirror<name> // $!bucket).subst: /^ "KV_" / }.";

method !build-stream {
    die Nats::Error.new: :message("Invalid bucket name: '$!bucket'") unless $!bucket ~~ /^ <[\w-]>+ $/;
    die Nats::Error.new: :message("The history of a bucket goes from 1 to 64") unless $!history ~~ 1..64;
    $!nats.stream: "KV_$!bucket", :!creates,
        |(:subjects["\$KV.$!bucket.>"] unless %!mirror),
        :$!description, :$!storage, :$!max-bytes, :$!num-replicas, :%!metadata, :%!placement, :%!republish,
        :max-msgs-per-subject($!history),
        :max-age($!ttl),
        :max-msg-size($!max-value-size),
        :duplicate-window($!ttl ?? $!ttl min 120 !! 120),
        :discard<new>, :allow-direct, :allow-rollup-hdrs, :deny-delete,
        |(:compression<s2> if $!compression),
        |(:allow-msg-ttl if $!limit-marker-ttl), :subject-delete-marker-ttl($!limit-marker-ttl),
        |(:mirror(%( |%!mirror, :name(bucket-stream %!mirror<name>) )) if %!mirror), :mirror-direct(?%!mirror),
        :sources(@!sources.map: { $_ ~~ Str ?? self!source: %( :name($_) ) !! self!source: $_ })
}

sub bucket-stream(Str $_) { .starts-with("KV_") ?? $_ !! "KV_$_" }

# The keys of a source are renamed to be on this bucket
method !source(%source) {
    my $name = bucket-stream %source<name>;
    %( :subject_transforms[{ :src("\$KV.{ $name.substr: 3 }.>"), :dest("\$KV.$!bucket.>") },], |%source, :$name )
}

# Emit the bucket when it's done
method create  { $!stream.create.map: { self } }
method update  { $!stream.update.map: { self } }
method destroy { $!stream.delete }
method info    { $!stream.info   }

method !subject(Str $key, Bool :$wildcards) {
    die Nats::Error.new: :message("Invalid key: '$key'")
        unless $key ~~ /^ <[-/_=.a..zA..Z0..9]>+ $/ && !$key.starts-with(".") && !$key.ends-with(".")
            || $wildcards && $key ~~ /^ [ "*" | <[-/_=a..zA..Z0..9]>+ ]* % "." [ "."? ">" ]? $/;
    $!prefix ~ $key
}

# The entry of the key, or Nil if it doesn't exist or was deleted
method get(Str $key, UInt :$revision) {
    with self!get: $key, :$revision { $_ unless .deleted } else { Nil }
}

method !get(Str $key, UInt :$revision) {
    my $subject = self!subject: $key;
    my $msg = await $revision ?? $!stream.msg($revision) !! $!stream.msg: :last($subject);
    CATCH { when Nats::Error::API { return Nil if .code == 404; .rethrow } }
    return Nil unless $msg.header("Nats-Subject") eq $subject;
    Entry.new:
        :$!bucket, :$key, :$msg,
        :revision($msg.header("Nats-Sequence").UInt),
        :created(DateTime.new: $msg.header("Nats-Time-Stamp"))
}

# Returns the new revision. With :new only if the key doesn't exist,
# with :revision only if that's still the last one
method put(Str $key, $value, UInt :$revision, Bool :$new = False, UInt :$ttl --> UInt) {
    my $subject = self!subject: $key;
    sub store($expected) {
        (await $!nats.publish: $subject, $value, :ack, :$ttl, :expected-last-subject-seq($expected)).json<seq>
    }
    return store $revision unless $new;
    try return store 0;
    my $error = $!;
    with self!get: $key { return store .revision if .deleted }
    $error.rethrow
}

# The history of the key is kept, with :purge it's removed. The :ttl is for the marker left by the :purge
method delete(Str $key, UInt :$revision, Bool :$purge = False, UInt :$ttl) {
    await $!nats.publish: self!subject($key), :ack, :$ttl, :expected-last-subject-seq($revision),
        |(:rollup<sub> if $purge), :headers{ :KV-Operation($purge ?? "PURGE" !! "DEL") }
}

method purge(Str $key, |c) { self.delete: $key, :purge, |c }

# The entries of these keys (or of all of them), and each one of its changes from now on. The last one
# that already existed has no .pending. Keys can have wildcards
method supply(*@keys, Bool :$history = False, Bool :$updates-only = False, Bool :$ignore-deletes = False,
    Bool :$meta-only = False, UInt :$from --> Supply) {
    $!stream.supply(|self!filter(@keys),
        :headers-only($meta-only),
        :opt-start-seq($from),
        :deliver-policy($from ?? "by_start_sequence" !! $updates-only ?? "new" !! $history ?? "all" !! "last_per_subject"),
    ).map({ self!entry: $_ }).grep: { !$ignore-deletes || !.deleted }
}

method Supply { $.supply }

method !filter(@keys) { :filter-subjects(@keys ?? @keys.map({ self!subject: $_, :wildcards }).Array !! ["$!prefix>"]) }

method !entry($msg) {
    my %meta := $msg.metadata;
    Entry.new: :$!bucket, :$msg, :key($msg.subject.substr: $!prefix.chars),
        :revision(%meta<stream-seq>), :created(%meta<time>), :pending(%meta<pending>)
}

method !stored(@keys, *%config) {
    $!stream.stored(|self!filter(@keys), |%config).map({ self!entry: $_ }).list
}

method keys(*@filters) {
    self!stored(@filters, :deliver-policy<last_per_subject>, :headers-only).grep(!*.deleted).map: *.key
}

# All the entries that are still stored for the key, the oldest first
method entries(Str $key) { self!stored: [$key] }

# Removes what is left of the deleted keys. The markers newer than :keep seconds are kept
method purge-deletes(Real :$keep = 30 * 60) {
    for self!stored([], :deliver-policy<last_per_subject>, :headers-only).grep: *.deleted {
        await $!stream.purge: :filter($!prefix ~ .key), |(:1keep if now - .created.Instant < $keep)
    }
}

# my %kv := await $nats.kv("bucket").create
method pairs {
    self!stored([], :deliver-policy<last_per_subject>).grep(!*.deleted).map: { .key => .value }
}

method kv       { $.pairs.map: { |.kv } }
method values   { $.pairs.map: *.value }
method iterator { $.pairs.iterator }
method list     { $.pairs.List }
method elems    { $.keys.elems }

# The adverbs are the options of get, put and delete: $kv<key>:new = "value"
method adverbs { <revision new ttl purge> }

method AT-KEY($key, |c)             { self.get(~$key, |c).?value // Nil }
method EXISTS-KEY($key, |c)         { self.get(~$key, |c).defined }
method ASSIGN-KEY($key, $value, |c) { self.put: ~$key, $value, |c; $value }
method DELETE-KEY($key, |c)         { my $value = self.AT-KEY: $key; self.delete: ~$key, |c; $value }
