# What only exists because of bugs of other compilers. Each one can go when its issue is closed, and the
# ones that are somewhere else have a WORKAROUND comment
unit module Nats::Workarounds;

# WORKAROUND(Raku++): this should be Promise.Supply, but there it emits the promise itself and never quits
# https://github.com/ash/rakupp/issues/414
sub emit-when(Promise $promise --> Supply) is export { supply { whenever $promise { .emit } } }

# WORKAROUND(Raku++): two types with the same name are the same type, so there each one has a number
# https://github.com/ash/rakupp/issues/413
my atomicint $next-id = 0;
sub type-name(Str $name --> Str) is export {
    $*RAKU.compiler.name eq "Raku++" ?? "$name#{ $next-id⚛++ }" !! $name
}
