# What only exists because of bugs of other compilers. Each one can go when its issue is closed, and the
# ones that are somewhere else have a WORKAROUND comment
unit module Nats::Workarounds;

# WORKAROUND(mutsu): this should be Promise.Supply, but there awaiting on it gives Nil if the promise isn't
# kept yet. It has no issue yet
sub emit-when(Promise $promise --> Supply) is export { supply { whenever $promise { .emit } } }
