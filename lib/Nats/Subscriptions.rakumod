use Nats;
use Nats::Route;
unit class Nats::Subscriptions;

has @.subscriptions;

sub subscribe(&block, Str :$queue, UInt :$max-messages) is export {
    @*SUBSCRIPTIONS.append: do for route-subjects &block -> $subject {
        -> Nats $nats {
            my $sub = $nats.subscribe:
                      $subject,
                      |(:$queue with $queue),
                      |(:$max-messages with $max-messages),
            ;
            $sub.supply.tap: -> $*MESSAGE {
                given route-args $*MESSAGE.subject {
                    block |$_ when &block.signature
                }
            }
        }
    }
}

# service "calc", :version<1.0.0>, { endpoint -> "sum", Int $a, Int $b { $a + $b } }
sub service(Str $name, &block, |c) is export {
    @*SUBSCRIPTIONS.push: -> Nats $nats {
        my $*SERVICE = $nats.service: $name, |c;
        block;
        $*SERVICE.start
    }
}

sub endpoint(|c) is export { $*SERVICE.endpoint: |c }

sub group(Str $prefix, &block, |c) is export {
    given $*SERVICE.group: $prefix, |c -> $*SERVICE { block }
}

sub message is export {
    $*MESSAGE
}

sub subscriptions(&block) is export {
    my @*SUBSCRIPTIONS;
    block;
    Nats::Subscriptions.new: :subscriptions(@*SUBSCRIPTIONS)
}
