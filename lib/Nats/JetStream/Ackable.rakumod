use JSON::Fast;
unit role Nats::JetStream::Ackable;

# Acknowledgement of a message that came from a JetStream consumer

# If it was already acked, naked or termed
has Bool $.answered = False;

method !answer(Str $answer) {
    $!answered = True;
    $.nats.publish: $.reply-to, $answer
}

# With :sync returns a Supply that emits when the server has confirmed it
multi method ack            { self!answer: "+ACK" }
multi method ack(:$sync!)   {
    return $.ack unless $sync;
    $!answered = True;
    $.nats.request: $.reply-to, "+ACK", :5timeout
}

# Acks this message and asks for the next one
method ack-next(Real :$timeout = 5) {
    $!answered = True;
    $.nats.request: $.reply-to, "+NXT", :$timeout
}

# Asks for more time to handle the message
method in-progress { $.nats.publish: $.reply-to, "+WPI" }

# To be redelivered, after :delay seconds
method nak(Real :$delay) {
    self!answer: $delay ?? "-NAK { to-json :!pretty, %( :delay(($delay * 1_000_000_000).Int) ) }" !! "-NAK"
}

# Never to be redelivered
method term(Str $reason = "") { self!answer: "+TERM $reason".trim }

# Acks the message if the block ends well and naks it, after :delay seconds, if the block dies.
# While it runs, every :keep-alive seconds, asks for more time (it should be less than the
# :ack-wait of the consumer). If the block answers by itself nothing else is sent
method transaction(&block, Real :$delay, Real :$keep-alive = 10, Bool :$sync = False) {
    my $working = Supply.interval($keep-alive, $keep-alive).tap: { $.in-progress unless $!answered };
    LEAVE $working.close;
    CATCH {
        default {
            try self.nak: |(:$delay with $delay) unless $!answered;
            .rethrow
        }
    }
    my \result = block |(self if &block.count);
    my \value  = result ~~ Promise:D ?? await result !! result;
    unless $!answered { $sync ?? await self.ack: :sync !! self.ack }
    value
}

# $JS.ACK.<stream>.<consumer>.<delivered>.<stream seq>.<consumer seq>.<timestamp>.<pending>
# Newer servers may add the domain and the account hash after $JS.ACK
method metadata(--> Map()) {
    my @tokens = $.reply-to.split(".").skip: 2;
    my $domain = @tokens.splice(0, 2).head if @tokens > 7;
    my ($stream, $consumer, *@numbers) = @tokens;
    my ($delivered, $stream-seq, $consumer-seq, $time, $pending) = @numbers.map: +*;
    :$stream, :$consumer, :$delivered, :$stream-seq, :$consumer-seq, :$pending,
    :time(DateTime.new: $time / 1_000_000_000),
    |(:$domain if $domain && $domain ne "_")
}
