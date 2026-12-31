use JSON::Fast;
unit role Nats::JetStream::Ackable;

# Acknowledgement of a message that came from a JetStream consumer

method !answer(Str $answer) { $.nats.publish: $.reply-to, $answer }

# With :sync returns a Supply that emits when the server has confirmed it
method ack(Bool :$sync = False) {
    $sync ?? $.nats.request: $.reply-to, "+ACK", :5timeout !! self!answer: "+ACK"
}

# Acks this message and asks for the next one
method ack-next(Real :$timeout = 5) { $.nats.request: $.reply-to, "+NXT", :$timeout }

# Asks for more time to handle the message
method in-progress { self!answer: "+WPI" }

# To be redelivered, after :delay seconds
method nak(Real :$delay) {
    self!answer: $delay ?? "-NAK { to-json :!pretty, %( :delay(($delay * 1_000_000_000).Int) ) }" !! "-NAK"
}

# Never to be redelivered
method term(Str $reason = "") { self!answer: "+TERM $reason".trim }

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
