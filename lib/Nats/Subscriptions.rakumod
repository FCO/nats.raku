use Nats;
unit class Nats::Subscriptions;

has @.subscriptions;

sub subscribe(&block, Str :$queue, UInt :$max-messages) is export {
    my @subjects = (
        [X] &block.signature.params.grep(!*.named).map: {
            .slurpy
            ?? (">",)
            !! .constraint_list.grep(* !~~ Code) || ("*",)
        }
    ).map: *.join: ".";

    @*SUBSCRIPTIONS.append: do for @subjects -> $subject {
        -> Nats $nats {
            my $sub = $nats.subscribe:
                      $subject,
                      |(:$queue with $queue),
                      |(:$max-messages with $max-messages),
            ;
            $sub.supply.tap: -> $*MESSAGE {
                given \(|$*MESSAGE.subject.split(".").map: &val) {
                    block |$_ when &block.signature
                }
            }
        }
    }
}

sub message is export {
    $*MESSAGE
}

sub subscriptions(&block) is export {
    my @*SUBSCRIPTIONS;
    block;
    Nats::Subscriptions.new: :subscriptions(@*SUBSCRIPTIONS)
}
