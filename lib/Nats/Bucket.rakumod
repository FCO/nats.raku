use Nats::Error;
use Nats::Adverbs;
use Nats::Workarounds;

my Lock $lock .= new;
my %types;

sub subtype(Mu \parent, Str $bucket, &connection, *%options) {
    my \type = Metamodel::ClassHOW.new_type: :name(type-name "{ parent.type-base.^name }[$bucket]");
    my \base = parent.type-base;
    # A Hash would itemize the arrays
    my %all := Map.new: |parent.type-options.pairs, |%options.pairs;
    type.^add_parent: parent;
    type.^add_method: "type-base",       my method { base };
    type.^add_method: "type-bucket",     my method { $bucket };
    type.^add_method: "type-connection", my method { connection };
    type.^add_method: "type-options",    my method { %all };
    type.^compose;
    type
}

# The same bucket on the same connection is always the same type
sub cached(%types, Mu \parent, Str $bucket, &connection) {
    $lock.protect: {
        my $key = "{ parent.type-base.^name }[$bucket]";
        %types{$key} := subtype parent, $bucket, &connection unless %types{$key}:exists;
        %types{$key}
    }
}

# Nats::KV["config"] is a Nats::KV, Nats::KV["config", :$nats] is a Nats::KV["config"] and
# Nats::KV["config", :$nats, :5history] is a Nats::KV["config", :$nats]. Without :nats it's the one
# from $*NATS. After an `is` it runs while it compiles: the options come as positional pairs, there is
# no $*NATS and the variable of the :nats is still empty, so they are read again on the first use
sub bucket-type(Mu \base, Str() $bucket, *@options where .all ~~ Pair, :$nats is raw = Nil, *%named) is export {
    my %options   := Map.new: |@options.grep(*.key ne "nats"), |%named.pairs;
    my $later      = @options.first: *.key eq "nats";
    my &connection = { $nats // $later.?value };
    my \named      = cached %types, base, $bucket, { Nil };
    my $current    = connection() // $*NATS // Nil;
    # They live as long as the connection
    my \connected  = $current.defined ?? cached($current.?bucket-types // {}, named, $bucket, { $current })
        !! $later.defined || !($nats =:= Nil) ?? subtype(named, $bucket, &connection) !! named;
    %options ?? subtype(connected, $bucket, { connected.type-connection }, |%options) !! connected
}

# What Nats::KV and Nats::ObjectStore have in common
role Nats::Bucket does Nats::Adverbs does Iterable {
    has     $!nats   is built;
    has     $!stream is built;
    has Str $.bucket is required;

    submethod TWEAK { self.stream if $!nats.defined }

    method type-base       { self.WHAT }
    method type-bucket     { Str }
    method type-connection { Nil }
    method type-options    { %() }

    # If the connection is already known, the type has it
    method new(Str() :$bucket = self.type-bucket, :$nats = self.type-connection // $*NATS // Nil, *%pars) {
        return self.bless: |(:$bucket with $bucket), |self.type-options, |%pars without $nats & $bucket;
        bucket-type(self.type-base, $bucket, :$nats).bless: :$bucket, :$nats, |self.type-options, |%pars
    }

    method nats {
        $!nats //= self.type-connection // $*NATS // die Nats::Error.new:
            :message("The bucket '$!bucket' has no connection: use :nats or \$*NATS")
    }

    # Two buckets are the same if they have the same name on the same connection
    multi method ACCEPTS(Nats::Bucket:D: Nats::Bucket:D \other) {
        other.isa(self.type-base) && other.bucket eq $!bucket && (try other.nats === self.nats) // False
    }

    multi method ACCEPTS(Nats::Bucket:U: Nats::Bucket:D \other) {
        return nextsame without self.type-bucket;
        my $nats = self.type-connection // $*NATS // Nil;
        other.isa(self.type-base) && other.bucket eq self.type-bucket
            && (!$nats.defined || (try other.nats === $nats) // False)
    }

    method stream { $!stream //= self.build-stream }

    method build-stream { ... }
}
