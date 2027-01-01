use JSON::Fast;
use Nats::Error;
use Nats::Route;
use Nats::Workarounds;
unit class Nats::Service;

my subset Name of Str where / ^ <[A..Za..z0..9_-]>+ $ /;
my subset SemVer of Str where
    / ^ [0 | <[1..9]> \d*] ** 3 % "." ["-" <[A..Za..z0..9.-]>+]? ["+" <[A..Za..z0..9.-]>+]? $ /;

class Endpoint {
    has Name    $.name      is required;
    has Str     $.subject   = $!name;
    has         $.queue     = "q";
    has         %.metadata;
    has         &.handler;
    has         $.nats;
    has         $!sub;
    has UInt    $.requests  = 0;
    has UInt    $.errors    = 0;
    has Str     $.last-error = "";
    has Real    $.processing-time = 0;
    has Lock    $!lock     .= new;
    has Promise $!idle;
    has UInt    $!running   = 0;

    method start {
        $!sub //= $!nats.subscribe: $!subject, |(:$!queue if $!queue);
        $!sub.supply.tap: { self!handle: $_ } if &!handler;
        self
    }

    # Without a block the requests come from here. Whoever is tapping it is who answers
    method supply(--> Supply) { $!sub.supply.do: { $!lock.protect: { $!requests++ } } }
    method Supply { $.supply }

    # The requests that have already arrived are still answered
    method stop(--> Promise) {
        return Promise.kept without $!sub;
        $!sub.drain.then: { await $_ with $!lock.protect: { $!idle if $!running } }
    }

    method reset {
        $!lock.protect: {
            $!requests = $!errors = $!processing-time = 0;
            $!last-error = "";
        }
    }

    method info  { %( :$!name, :$!subject, :queue_group($!queue || ""), :%!metadata ) }
    method stats {
        $!lock.protect: {
            %(
                :$!name,
                :$!subject,
                :queue_group($!queue || ""),
                :num_requests($!requests),
                :num_errors($!errors),
                :last_error($!last-error),
                :processing_time(nanos $!processing-time),
                :average_processing_time(nanos($!processing-time) div ($!requests || 1)),
            )
        }
    }

    sub nanos($seconds) { ($seconds × 1e9).Int }

    method !handle($message) {
        my $began = now;
        $!lock.protect: { $!requests++; $!idle .= new unless $!running++ }

        my $answer = try &!handler($message);
        return self!finish: $message, $began, $! if $!;

        # With a Promise or a Supply it works on other requests while that isn't done
        given $answer {
            when Promise|Supply {
                (.isa(Promise) ?? .&emit-when !! $_).tap:
                    { self!reply: $message, $_ },
                    done => { self!finish: $message, $began },
                    quit => { self!finish: $message, $began, $_ },
            }
            default {
                try self!reply: $message, $answer unless $message.replied;
                self!finish: $message, $began, $!
            }
        }
    }

    method !reply($message, $_) {
        when Str|Blob  { $message.reply: $_ }
        when *.defined { $message.reply-json: $_ }
        default        { $message.reply }
    }

    method !finish($message, $began, $error?) {
        my $code = $error ~~ Nats::Error::Service ?? $error.code !! 500;
        with $error { try { $message.reply-error: .message, :$code } }
        $!lock.protect: {
            $!processing-time += now - $began;
            with $error {
                $!errors++;
                $!last-error = "$code:{ .message }";
            }
            $!idle.keep unless --$!running;
        }
    }
}

# Endpoints with the same prefix
class Group {
    has     $.service is required;
    has Str $.prefix  is required;
    has     $.queue;

    method endpoint(|c)           { $!service.endpoint: :$!prefix, :$!queue, |c }
    method group(Str $prefix, |c) { $!service.group: "$!prefix.$prefix", :$!queue, |c }
}

has          $.nats        is required;
has Name     $.name        is required;
has Str()    $.version     = "0.0.1";
has Str      $.description = "";
has          %.metadata;
has          $.queue       = "q";
has Str      $.id          = $!nats.unique-id;
has DateTime $.started;
has Endpoint @.endpoints;
has          @!monitoring;

submethod TWEAK(Bool :$start = True) {
    die Nats::Error.new: :message("Invalid version: '$!version'") unless $!version ~~ SemVer;
    self!listen if $start;
}

# $service.endpoint: "sum", { .json.sum }
multi method endpoint(
    Str   $name,
          &handler?,
    Str  :$prefix,
    Str  :$subject = $name,
         :$queue   = $!queue,
         *%args,
) {
    my $endpoint = Endpoint.new:
        :$name,
        :subject(join ".", |($prefix with $prefix), $subject),
        :$queue,
        :$!nats,
        |(:&handler with &handler),
        |%args;
    @!endpoints.push: $endpoint;
    $endpoint.start if $!started;
    $endpoint
}

# $service.endpoint: -> "sum", Int $a, Int $b { $a + $b }
multi method endpoint(&route, Str :$prefix, Str :$name, *%args) {
    my $skip = $prefix.defined ?? $prefix.split(".").elems !! 0;
    my &handler = -> $*MESSAGE {
        my \args = route-args $*MESSAGE.subject, :$skip;
        die Nats::Error::Service.new: :400code, :message("Bad request") unless args ~~ &route.signature;
        route |args
    }
    for route-subjects &route -> $subject {
        self.endpoint:
            $name // $subject.split(".").grep(none <* \>>).join("-"),
            &handler,
            :$subject,
            |(:$prefix with $prefix),
            |%args
    }
}

method group(Str $prefix, :$queue = $!queue) { Group.new: :service(self), :$prefix, :$queue }

# Resolves with the service when the server already knows about it. It's only needed with :!start
# or to wait for that
method start(--> Promise) {
    self!listen unless $!started;
    $!nats.flush.then: { .result; self }
}

method !listen {
    $!started = DateTime.now.utc;
    @!endpoints>>.start;
    for :PING{ self.ping }, :INFO{ self.info }, :STATS{ self.stats } -> (:key($verb), :value(&answer)) {
        for "", ".$!name", ".$!name.$!id" -> $target {
            given $!nats.subscribe: "\$SRV.$verb$target" {
                .supply.tap: { .reply-json: answer if .?reply-to };
                @!monitoring.push: $_
            }
        }
    }
}

# What has already arrived is still answered
method stop(--> Promise) {
    Promise.allof(|@!endpoints>>.stop, |@!monitoring.splice.map: *.drain)
}

method reset { @!endpoints>>.reset }

method ping { self!answer: "ping" }
method info { self!answer: "info", :$!description, :endpoints(@!endpoints>>.info) }

method stats {
    self!answer: "stats", :started($!started.Str), :endpoints(@!endpoints>>.stats)
}

method !answer(Str $type, *%data) {
    %( :type("io.nats.micro.v1.{ $type }_response"), :$!name, :$!id, :$!version, :%!metadata, |%data )
}
