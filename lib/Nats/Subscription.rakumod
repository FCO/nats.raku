unit class Nats::Subscription;

my atomicint $next-sid = 0;
has Str       $.subject is required;
has Str       $.queue;
has UInt      $.sid = $next-sid⚛++;
has UInt      $.max-messages is rw;
has UInt      $.max-pending  = 65_536;
has           $.nats;
has UInt      $.delivered = 0;
has UInt      $.dropped   = 0;
has atomicint $!pending   = 0;
has Channel   $!incoming .= new;
has Lock      $!lock     .= new;
has Bool      $!piping    = False;
has Promise   $.closed   .= new;

# Keeps the messages until someone taps it
has Supplier::Preserving $!messages .= new;

# The messages go through a Channel so whoever is tapping the supply
# never blocks the connection (it can even await for a request)
method supply(--> Supply) {
    $!lock.protect: {
        unless $!piping {
            $!piping = True;
            $!incoming.Supply.tap:
                { $!messages.emit: $_; $!pending⚛-- },
                done => { $!messages.done; $!closed.keep };
        }
    }
    $!messages.Supply
}

# whenever calls it, so it's possible to use the subscription directly
method Supply { $.supply }

method pending { ⚛$!pending }

# Returns False if the message was dropped because the subscriber is too slow
method deliver($msg --> Bool) {
    if $!pending >= $!max-pending {
        $!dropped++;
        return False
    }
    $!pending⚛++;
    $!delivered++;
    # It may have been unsubscribed right now
    try $!incoming.send: $msg;
    self.done if $.finished;
    True
}

method finished { ?($!max-messages && $!delivered >= $!max-messages) }

method done { try $!incoming.close }

method unsubscribe(UInt :$max-messages) {
    $!nats.unsubscribe: $!sid, |(:$max-messages if $max-messages);
}

# Stops receiving, but handles everything that has already been sent by the server
method drain(--> Promise) { $!nats.drain: self }
