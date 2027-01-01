unit class Nats::Subscription;

# The end of the messages
my class End {}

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
has           @!incoming;
has Lock      $!lock     .= new;
has Bool      $!ended     = False;
has Bool      $!wanted    = False;
has Bool      $!piping    = False;
has Promise   $.closed   .= new;

# Keeps the messages until someone taps it
has Supplier::Preserving $!messages .= new;

# The messages are delivered by another thread, so whoever is tapping the supply never blocks
# the connection (it can even await for a request). It isn't a Channel because, on Rakudo, closing
# one can lose what was sent just before it
method supply(--> Supply) {
    $!lock.protect: { $!wanted = True; self!pipe }
    $!messages.Supply
}

# Always called with the lock
method !pipe {
    return if !$!wanted || $!piping || !@!incoming;
    $!piping = True;
    $*SCHEDULER.cue: {
        while self!next -> ($msg) {
            if $msg ~~ End {
                $!messages.done;
                $!closed.keep
            } else {
                $!messages.emit: $msg;
                $!pending⚛--
            }
        }
    }
}

# On a list, because the message could be false
method !next {
    $!lock.protect: { ($!piping = ?@!incoming) ?? (@!incoming.shift,) !! () }
}

method !push($msg) {
    $!lock.protect: {
        return if $!ended;
        $!ended = $msg ~~ End;
        @!incoming.push: $msg;
        self!pipe
    }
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
    self!push: $msg;
    self.done if $.finished;
    True
}

method finished { ?($!max-messages && $!delivered >= $!max-messages) }

method done { self!push: End.new }

method unsubscribe(UInt :$max-messages) {
    $!nats.unsubscribe: $!sid, |(:$max-messages if $max-messages);
}

# Stops receiving, but handles everything that has already been sent by the server
method drain(--> Promise) { $!nats.drain: self }
