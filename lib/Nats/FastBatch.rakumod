use Nats::Error;
use Nats::Workarounds;

# The messages are stored while they are being published, and the server says how many can come before
# its next ack, so it's as fast as the stream can handle:
# https://github.com/nats-io/nats-architecture-and-design/blob/main/adr/ADR-50.md
unit class Nats::FastBatch;

# The operations of a message
my enum Operation <START APPEND COMMIT-STORING COMMIT PING>;

has                   $.nats        is required;
has Bool              $.gaps-ok     = False;
# At most how many messages for each ack, and how many acks can be missing
has UInt              $.flow        = 100;
has UInt              $.outstanding where 1..3 = 2;
has Real              $.timeout     = 5;
has UInt              $.sent        = 0;
has UInt              $.acked       = 0;
# The positions that were lost and, for each position that the server refused, its error
has Range             @.gaps;
has Nats::Error::API  %.errors{UInt};
has                   $.ack         handles <json payload>;
has Str               $!inbox       = $!nats.inbox;
has Str               $!subject;
# For each how many messages there is an ack. It's only known after the first answer
has UInt              $!every;
has Promise           $!news       .= new;
has Promise           $!end        .= new;
has Instant           $!last-sent   = now;
has Instant           $!last-heard  = now;
has Instant           $!waiting-since;
has Bool              $!committed   = False;
has Lock              $!lock       .= new;
has                   $!sub;
has Tap               $!clock;

# How many messages were handled. Without :gaps-ok, all of them were stored
method count { $!ack ?? $.json<count> // 0 !! $!acked }

# Waits for the server when it's too far behind. Accepts the same as Nats.publish
method publish(Str $subject, $payload = "", :$ack, :$reply-to, *%options) {
    self!when: { !$!sent || $!every && $!sent < $!acked + $!every × $!outstanding }, {
        self!listen unless $!sent;
        $!subject = $subject;
        self!send: $!sent ?? APPEND !! START, $!sent + 1, $subject, $payload, |%options;
        $!sent++
    }
}

# Publishes everything that the block publishes, and it's done when the server has stored it
method run(&block --> Promise) {
    start {
        LEAVE self!close;
        {
            block self;
            # Even if the block died what was already sent is stored, so the batch has to end
            CATCH { default { try self!commit; .rethrow } }
        }
        self!commit;
        self
    }
}

method !commit {
    return if !$!sent || $!committed;
    self!when: { $!every }, {
        $!committed = True;
        self!send: COMMIT, $!sent + 1, $!subject
    }
    $!waiting-since = now;
    await $!end;
    self!check
}

# Runs the block as soon as the condition is true, or dies if the batch has ended
method !when(&condition, &block) {
    loop {
        my $news;
        $!lock.protect: {
            self!check;
            if condition() {
                $!waiting-since = Nil;
                return block
            }
            $!waiting-since //= now;
            $news = $!news
        }
        await $news
    }
}

method !check {
    return unless $!end;
    $!end.result;
    # It ended before the commit, or without everything
    die Nats::Error::Batch.new: :batch(self), :cause(%!errors.values.head) if !$!gaps-ok && $.count < $!sent || !$!committed
}

method !send(Operation $operation, UInt $position, $subject, $payload = "", |c) {
    my $reply-to = ($!inbox, $!flow, $!gaps-ok ?? "ok" !! "fail", $position, +$operation, '$FI').join: ".";
    $!nats.publish: $subject, $payload, :$reply-to, |c;
    $!last-sent = now
}

method !listen {
    $!sub   = $!nats.subscribe: "$!inbox.>";
    $!last-heard = now;
    $!sub.supply.tap: { self!handle: $_ }
    $!clock = Supply.interval(1, 1).tap: { self!tick }
}

method !close {
    .close with $!clock;
    try .unsubscribe with $!sub
}

# An ack can be lost, and the server forgets a batch after 10 seconds without messages
method !tick {
    $!lock.protect: {
        return if $!end;
        with $!waiting-since {
            return self!finish: Nats::Error::Timeout.new: :message("Timeout waiting for an ack of the batch")
                if now - ($_ max $!last-heard) > $!timeout
        }
        try self!send: PING, $!sent, $!subject
            if !$!committed && now - ($!last-sent max $!last-heard) > ($!waiting-since ?? .5 !! 3)
    }
}

method !handle($msg) {
    $!lock.protect: {
        $!last-heard = now;
        return self!finish: $msg.error if $msg.status;
        given $msg.json {
            when .<type>.not    { self!ended: $msg }
            when .<type> eq "ack" {
                $!acked max= .<seq>;
                $!every    = .<msgs> max 1;
            }
            when .<type> eq "gap" { @!gaps.push: .<last_seq> ..^ .<seq> }
            when .<type> eq "err" { %!errors{.<seq>} = api-error .<error> }
        }
        $!news.keep;
        $!news .= new
    }
}

method !ended($msg) {
    with $msg.json<error> { return self!finish: api-error $_ }
    return self!finish: Nats::Error.new: :message("The server doesn't support fast batches") without $msg.json<batch>;
    $!ack = $msg;
    self!finish
}

method !finish($error?) {
    return if $!end;
    $error ?? $!end.break($error) !! $!end.keep;
    $!news.keep;
    $!news .= new
}

sub api-error($_) { Nats::Error::API.new: :message(.<description>), :code(.<code>), :err-code(.<err_code>) }
