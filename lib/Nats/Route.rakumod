unit module Nats::Route;

# The subjects that a signature can match: -> "a", Int $, *@ {} is a.*.>
sub route-subjects(&block) is export {
    ([X] &block.signature.params.grep(!*.named).map: {
        .slurpy
        ?? (">",)
        !! .constraint_list.grep(* !~~ Code) || ("*",)
    }).map: *.join: "."
}

# The arguments to call it with. <10> is an Int and a Str, so it matches any of them
sub route-args(Str $subject, UInt :$skip = 0) is export {
    \(|$subject.split(".").skip($skip).map: &val)
}
