use Nats::Error;
use Nats::Adverbs;

# Nats::KV["config", :5history] is a Nats::KV of that bucket. After an `is` the options come as positional pairs
sub bucket-type(Mu \type, Str() $bucket, *@options where .all ~~ Pair, *%options) is export {
    my \bucket = Metamodel::ClassHOW.new_type: :name("{ type.^name }[$bucket]");
    bucket.^add_parent: type;
    bucket.^add_method: "new", my method new(*%pars) { self.bless: :$bucket, |%(@options), |%options, |%pars }
    bucket.^compose;
    bucket
}

# What Nats::KV and Nats::ObjectStore have in common. The connection is only looked for on the
# first use, because `my %kv is Nats::KV["config"]` can create the bucket before the program runs
role Nats::Bucket does Nats::Adverbs does Iterable {
    has     $!nats   is built;
    has     $!stream is built;
    has Str $.bucket is required;

    submethod TWEAK { self.stream if $!nats.defined }

    method nats {
        $!nats //= $*NATS // die Nats::Error.new: :message("The bucket '$!bucket' has no connection: use :nats or \$*NATS")
    }

    method stream { $!stream //= self.build-stream }

    method build-stream { ... }
}
