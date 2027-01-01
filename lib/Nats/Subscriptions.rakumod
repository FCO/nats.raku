use Nats;
use Nats::Error;
use Nats::Route;
unit class Nats::Subscriptions;

has @.subscriptions;

multi subscribe(&block, Str :$queue, UInt :$max-messages) is export {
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
                # Otherwise it would end the whole program
                CATCH { default { note "{ message.subject }: { .message }" } }
            }
        }
    }
}

# The same, but with the messages of a stream: subscribe :stream<orders>, :durable<worker>, -> "orders", Int $id {}
# Without :durable the consumer only exists while it's connected. With :transaction, that may also be a hash with
# the options of Message.transaction, the block handles one message at a time and it's acked when the block ends
# or naked when it dies. Accepts the options of a consumer
multi subscribe(&block, Str :$stream!, Str :$durable, :$transaction, UInt :$batch = $transaction ?? 1 !! 100, *%config) is export {
    # The second one would take the messages of the first one
    die Nats::Error.new: :message("There is already a subscription with :durable<$durable> on the stream $stream")
        if $durable && %*DURABLES{"$stream $durable"}++;

    @*SUBSCRIPTIONS.push: -> Nats $nats {
        start {
            my @filter-subjects = route-subjects &block;
            my $consumer = await $nats.stream($stream).consumer(|($_ with $durable), :@filter-subjects, |%config).create;
            $consumer.supply(:$batch).tap: -> $*MESSAGE {
                given route-args $*MESSAGE.subject -> \args {
                    when args !~~ &block.signature { message.term: "It doesn't match the signature" }
                    when !$transaction             { block |args }
                    message.transaction: { block |args }, |($transaction if $transaction ~~ Associative);
                    CATCH { default { note "{ message.subject }: { .message }" } }
                }
            }
        }
    }
}

# service "calc", :version<1.0.0>, { endpoint -> "sum", Int $a, Int $b { $a + $b } }
sub service(Str $name, &block, |c) is export {
    @*SUBSCRIPTIONS.push: -> Nats $nats {
        my $*SERVICE = $nats.service: $name, |c, :!start;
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
    my %*DURABLES;
    block;
    Nats::Subscriptions.new: :subscriptions(@*SUBSCRIPTIONS)
}

=begin pod

=head1 NAME

Nats::Subscriptions - Cro-like routes for subjects and streams

=head1 SYNOPSIS

=begin code :lang<raku>
use Nats::Client;
use Nats::Subscriptions;

my $client = Nats::Client.new: subscriptions => subscriptions {
    subscribe -> "user", Int $id {
        message.?reply-json: %( :$id )
    }

    subscribe :stream<orders>, :durable<worker>, :transaction, -> "orders", Int $id {
        say "order $id: ", message.payload
    }
}

$client.start;
react whenever signal(SIGINT) { $client.stop; exit }
=end code

=head1 subscribe

The signature of the block is the subject: literals are themselves, any other
parameter is a C<*> and a slurpy is a C<< > >>. A message only runs the block if it
matches the signature, and it's available on C<message>.

Without C<:stream> it's a core NATS subscription, that accepts C<:queue> and C<:max-messages>. If the
block dies the error goes to C<$*ERR> and it goes on with the next message.

With C<:stream> the messages come from a JetStream consumer, created on C<start>. The stream must already exist.

=item C<:durable> — name of the consumer, one for each route. Without it the consumer is ephemeral
=item C<:transaction> — acks when the block ends and naks when it dies. It may be a Hash with the options of C<transaction>, like C<:transaction{ :5delay }>
=item C<:batch> — how many messages it asks for each time (default: 100, or 1 with C<:transaction>)
=item any option of a consumer, like C<:deliver-policy<new>> or C<:5max-deliver>

Without C<:transaction> the block must call C<message.ack>. A message that doesn't
match the signature is termed, so this consumer doesn't receive it again.

=end pod
