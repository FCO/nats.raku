use Nats::Error;
unit role Nats::Adverbs does Associative;

# The adverbs that AT-KEY, ASSIGN-KEY, DELETE-KEY and EXISTS-KEY accept
method adverbs { ... }

# Raku doesn't give them the adverbs that it doesn't know
multi postcircumfix:<{ }>(Nats::Adverbs:D \store, \key, Bool :$delete, Bool :$exists, *%adverbs) is raw is default is export {
    nextsame if %adverbs.keys (&) <k v kv p>;
    validate store, %adverbs;

    return key.map({ postcircumfix:<{ }> store, $_, |(:$delete with $delete), |(:$exists with $exists), |%adverbs }).eager.List
        if key ~~ Iterable;
    return store.DELETE-KEY: key, |%adverbs            if $delete;
    return store.EXISTS-KEY(key, |%adverbs) == $exists if $exists.defined;

    # It's only read once
    my $read;
    my $value is default(Nil);
    Proxy.new:
        FETCH => method { $read++ ?? $value !! ($value = store.AT-KEY: key, |%adverbs) },
        STORE => method (\new) { $read = 0; store.ASSIGN-KEY: key, new, |%adverbs }
}

# How newer Rakudos assign, the older ones use the Proxy
multi postcircumfix:<{ }>(Nats::Adverbs:D \store, \key, \new, *%adverbs) is raw is default is export {
    validate store, %adverbs;

    return store.ASSIGN-KEY: key, new, |%adverbs unless key ~~ Iterable;
    (key.list Z new.list).map(-> (\key, \new) { store.ASSIGN-KEY: key, new, |%adverbs }).eager.List
}

# WORKAROUND(Raku++ 5.13.0, mutsu 2.1.0): there %kv<a b> = 1, 2 comes as only one key, a list. On mutsu
# it is already fixed for the next release
multi method ASSIGN-KEY(Iterable $keys, $values, |c) {
    ($keys.list Z $values.list).map(-> ($key, $value) { self.ASSIGN-KEY: $key, $value, |c }).eager.List
}

sub validate(\store, %adverbs) {
    my @unexpected = (%adverbs.keys (-) store.adverbs).keys.sort;
    die Nats::Error.new: :message("Unexpected adverbs on a { store.^name }: @unexpected[]") if @unexpected;
}
