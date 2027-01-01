use Nats;
unit class NatsServer;

# A nats-server that only exists for one test. It needs nats-server in the PATH or in NATS_SERVER_BIN

has UInt      $.port      = free-port;
has Str       $.config    = "";
has Bool      $.jetstream = False;
has           @.args;
has IO::Path  $.dir       = $*TMPDIR.add: "nats-raku-{ $*PID }-$!port";
has           $!proc;
has Promise   $!running;

sub binary { %*ENV<NATS_SERVER_BIN> // ($*SPEC.path.map(*.IO.add: "nats-server").first(*.e) // "").Str }

method available(--> Bool) { ?binary }

sub free-port {
    my $socket = IO::Socket::INET.new: :listen, :localhost<127.0.0.1>, :0localport;
    LEAVE .close with $socket;
    $socket.localport
}

method start {
    $!dir.mkdir;
    $!dir.add("nats.conf").spurt: $!config;
    $!proc = Proc::Async.new: binary, "-a", "127.0.0.1", "-p", $!port, "-c", $!dir.add("nats.conf"),
        |("-js", "-sd", $!dir if $!jetstream), |@!args;
    my Promise $ready .= new;
    my $log = "";
    $!proc.stderr.tap: { $log ~= $_; try $ready.keep if $log.contains: "Server is ready" }
    $!proc.stdout.tap: { ; }
    $!running = $!proc.start;
    await Promise.anyof: $ready, $!running, Promise.in: 10;
    die "nats-server did not start: $log" unless $ready;
    self
}

method stop(Signal :$signal = SIGKILL) {
    $!proc.kill: $signal;
    # Sinking it would throw because of the signal
    my $ = try await $!running;
    self
}

method clean {
    self.stop;
    run "rm", "-rf", $!dir
}

method url { "nats://127.0.0.1:$!port" }

method client(|c) {
    my $nats = Nats.new: :servers[$.url], |c;
    await $nats.start;
    $nats
}
