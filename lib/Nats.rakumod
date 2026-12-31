unit class Nats;
use URL;
use JSON::Fast;
use Nats::Error;
use Nats::Grammar;
use Nats::Actions;
use Nats::Data;
use Nats::Message;
use Nats::Subscription;
use Nats::JetStream;
use Nats::KV;
use Nats::ObjectStore;
use Nats::Service;

has $.socket-class       = IO::Socket::Async;
has %!subs;
has URL()    @.servers   = self.default-url;
has Supplier $!supplier .= new;
has Supply   $.supply    = $!supplier.Supply;

# CONNECT options
has Str  $.name;
has Bool $.echo     = True;
has Bool $.verbose  = False;
has Bool $.pedantic = False;

# Authentication, the callables are called every time it (re)connects
has       $.user;
has       $.password;
has       $.token;
has Str() $.nkey;
has       $.jwt;
has IO()  $.creds;

# TLS, with the options of IO::Socket::Async::SSL (:ca-file, :insecure...)
has Bool() $.tls       = False;
has Bool   $.tls-first = False;
has        %.tls-options;

has Real $.connect-timeout  = 2;
has Bool $.randomize        = True;
has Bool $.discover-servers = True;
has Bool $.reconnect        = True;
has Bool $.retry-connect    = False;
has Int  $.max-reconnects   = 60;
has Real $.reconnect-wait   = 2;
has Real $.reconnect-jitter = .1;
has UInt $.reconnect-buffer = 8 * 1024 * 1024;
has Real $.ping-interval    = 120;
has UInt $.max-pings-out    = 2;
has UInt $.max-pending      = 65_536;
has Str  $.inbox-prefix     = "_INBOX";
has Str  $.js-domain;

has Str      $.status    = "disconnected";
has          %.info;
has URL      $.connected-to;
has          $!url-token;
has          %.stats     = <in-msgs in-bytes out-msgs out-bytes reconnects> X=> 0;
has Supplier $!events   .= new;
has Lock     $!lock     .= new;
has          $!socket;
has Bool     $!secure    = False;
has Tap      $!tap;
has Tap      $!pinger;
has Buf      $!buffer   .= new;
has          %!head;
has          @!offline;
has Promise  $!start;
has Promise  $!handshake;
has Promise  @!pongs;

has Bool() $!DEBUG = %*ENV<NATS_DEBUG>;

method default-url { URL.new: %*ENV<NATS_URL> // "nats://127.0.0.1:4222" }

method headers-supported(--> Bool) { ?%!info<headers> }

# Pairs of what happens with the connection: connected, disconnected, reconnected, closed,
# error, lame-duck, slow-consumer and discovered
method events(--> Supply) { $!events.Supply }

method !event(Pair $event) {
    self!debug: "event", $event;
    $!events.emit: $event
}

method start(--> Promise) {
    $!start //= start {
        $!status = "connecting";
        with self!connect-to-any {
            unless $!retry-connect {
                self!close;
                .rethrow
            }
            $!status = "reconnecting";
            self!reconnect
        }
        self
    }
}

method stop { self!close }

# Tries every server once. Returns the last error if none of them worked
method !connect-to-any {
    my $error;
    for $!randomize ?? @!servers.pick(*) !! @!servers.List -> $url {
        return if $!status eq "closed";
        self!debug: "connecting to { $url.hostname }";
        try {
            self!open: $url;
            return
        }
        $error = $! ~~ Nats::Error ?? $! !! Nats::Error.new: :message(~$!);
        self!debug: "failed to connect: { $error.message }";
        self!close-socket;
    }
    $error
}

method !open($url) {
    # nats://token@server is parsed as part of the hostname
    my ($host, $token) = $url.hostname.split("@").reverse;
    my $port = $url.port // 4222;
    my $tls = $!tls || $url.scheme eq "tls" | "wss";
    my $ws  = $url.scheme eq "ws" | "wss";
    $!connected-to = $url;
    $!url-token    = $token;
    $!buffer      .= new;
    %!head         = ();
    my $handshake  = $!handshake = Promise.new;
    $!secure       = False;

    self!before-timeout: start {
        my $socket = await $!socket-class.connect: $host, $port;
        # Too late, it's already trying the next one
        return $socket.close if $handshake !=== $!handshake;
        $!socket = $socket;
        self!upgrade: $host if $tls && ($!tls-first || $ws);
        $!socket = await self!websocket.connect: $!socket, :host("$host:$port") if $ws;
        self!listen;
        await $handshake;
    }
    self!connected;
}

method !before-timeout(Promise $promise) {
    await Promise.anyof: $promise, Promise.in: $!connect-timeout;
    die Nats::Error::Timeout.new: :message("Timeout connecting to { $!connected-to.hostname }") unless $promise;
    await $promise
}

method !websocket { (require Nats::WebSocket) }

# IO::Socket::Async::SSL only decrypts when something arrives. If the INFO came together
# with the end of the handshake, it would wait forever
my role Nudgeable {
    has Supplier $!nudges .= new;
    method nudge { $!nudges.emit: Blob.new }
    method Supply(|c) {
        my $data = callsame;
        supply {
            whenever $data           { .emit; LAST done }
            whenever $!nudges.Supply { .emit }
        }
    }
}

method !upgrade(Str $host) {
    my \SSL = try (require IO::Socket::Async::SSL);
    die Nats::Error.new: :message("Install IO::Socket::Async::SSL to use TLS") if SSL =:= Nil;
    my $plain = $!socket but Nudgeable;
    $!socket = await SSL.upgrade-client: $plain, :$host, |%!tls-options;
    $plain.nudge;
    $!secure = True;
}

method !listen {
    my $socket = $!socket;
    $!tap = $socket.Supply(:bin).tap:
        { self!read: $_ if $socket === $!socket },
        done => { self!disconnected: $socket },
        quit => { self!disconnected: $socket };
}

# Answers the first INFO
method !shake-hands {
    return self!send-connect
        if $!secure || !(%!info<tls_required> || $!tls || $!connected-to.scheme eq "tls");
    $!tap.close;
    start {
        self!upgrade: $!connected-to.hostname;
        self!listen;
        self!send-connect;
        CATCH { default { try $!handshake.break: $_ } }
    }
}

method !send-connect {
    @!pongs = $!handshake,;
    # Wrong credentials, for example
    CATCH { default { try $!handshake.break: $_ } }
    self!send: "CONNECT { to-json :!pretty, :sorted-keys, self!connect-options }\r\nPING\r\n"
}

method !connect-options {
    my %creds = $!creds ?? self!read-creds !! ();
    my $jwt   = %creds<jwt> // value $!jwt;
    my $user  = value($!user) // $!connected-to.username;
    my $pass  = value($!password) // $!connected-to.password;
    my $token = value($!token) // $!url-token;
    my $key;
    with %creds<seed> // $!nkey {
        require Nats::Crypto;
        $key = ::("Nats::Crypto::NKey").new: :seed($_);
    }

    %(
        :$!verbose, :$!pedantic, :$!echo, :headers, :no_responders, :1protocol,
        :lang<raku>, :version(~($?DISTRIBUTION.?meta<version> // "0")), :tls_required($!secure),
        |(:$!name             if $!name),
        |(:$user              if $user),
        |(:$pass              if $pass),
        |(:auth_token($token) if $token),
        |(:$jwt               if $jwt),
        |(:nkey($key.public-key)            if $key && !$jwt),
        |(:sig($key.sign: %!info<nonce>)    if $key && %!info<nonce>),
    )
}

sub value($_) { $_ ~~ Callable && .defined ?? .() !! $_ }

method !read-creds {
    my ($jwt, $seed) = $!creds.slurp.comb(/ "-----BEGIN " \N+ \n \s* <( \S+ )> \s* "---" /);
    %( :$jwt, :$seed )
}

# After the handshake: resubscribes and sends everything that was waiting for a connection
method !connected {
    $!lock.protect: {
        for %!subs.values.sort: *.sid {
            self!send: "SUB { (.subject, .queue // Empty, .sid).join: " " }\r\n";
            self!send: "UNSUB { .sid } { .max-messages - .delivered }\r\n" if .max-messages;
        }
        self!send: $_ for @!offline;
        @!offline = ();
        $!status = "connected";
    }
    $!pinger = Supply.interval($!ping-interval, $!ping-interval).tap: { self!check-connection } if $!ping-interval > 0;
    self!event: (:connected($!connected-to));
}

method !check-connection {
    return self!disconnected: $!socket if @!pongs >= $!max-pings-out;
    self.ping
}

method !close-socket {
    .close with $!pinger;
    .close with $!tap;
    my $socket = $!socket;
    $!socket = $!pinger = $!tap = Nil;
    # A TLS socket waits for the other side to close
    start { try $socket.close } if $socket;
    for @!pongs.splice { try .break: Nats::Error::Closed.new: :message("Connection lost") }
}

method !disconnected($socket) {
    unless $!handshake {
        return try $!handshake.break: Nats::Error::Closed.new: :message("Connection closed by the server")
    }
    $!lock.protect: {
        return unless $socket === $!socket && $!status eq "connected" | "draining";
        return self!close if !$!reconnect || $!status eq "draining";
        $!status = "reconnecting";
    }
    self!close-socket;
    self!event: (:disconnected($!connected-to));
    start self!reconnect
}

# Drops the current connection and gets a new one
method force-reconnect { self!disconnected: $!socket }

method !reconnect {
    for $!max-reconnects < 0 ?? ^Inf !! ^$!max-reconnects {
        await Promise.in: $!reconnect-wait + $!reconnect-jitter.rand if $_;
        with self!connect-to-any {
            self!event: (:error($_))
        } else {
            return if $!status eq "closed";
            %!stats<reconnects>++;
            return self!event: (:reconnected($!connected-to))
        }
    }
    self!close
}

method !close {
    $!lock.protect: {
        return if $!status eq "closed";
        $!status = "closed";
    }
    self!close-socket;
    .done for %!subs.values;
    %!subs = ();
    self!event: (:closed);
}

# Handles everything that has already arrived, sends everything that is
# waiting to be sent and closes the connection
multi method drain(--> Promise) {
    start {
        my @subs = %!subs.values;
        $!status = "draining";
        await @subs.map: { self.drain: $_ };
        await self.flush;
        self!close
    }
}

multi method drain(Nats::Subscription $sub --> Promise) {
    self!print: "UNSUB", $sub.sid;
    start {
        # After the pong nothing else will arrive
        await self.flush;
        %!subs{$sub.sid}:delete;
        $sub.done;
        $sub.supply;
        await $sub.closed
    }
}

method !read($chunk) {
    $!buffer.append: $chunk ~~ Blob ?? $chunk !! $chunk.encode;
    my $pos = 0;
    loop {
        if %!head {
            last if $!buffer.elems < $pos + %!head<size> + 1;
            my $data = $!buffer.subbuf: $pos, %!head<size>;
            $pos += %!head<size>;
            # The payload is followed by the end of the line
            last $pos -= %!head<size> if $!buffer[$pos] == 13 && $!buffer.elems < $pos + 2;
            $pos += $!buffer[$pos] == 13 ?? 2 !! 1;
            my %head := %!head;
            %!head := {};
            self!receive: Nats::Message.new: |%head, :$data, :nats(self);
        } else {
            my $end = self!find-newline($pos) // last;
            my $line = $!buffer.subbuf($pos, $end - $pos).decode("utf8-c8").trim-trailing;
            $pos = $end + 1;
            self!in: $line;
            next unless $line;
            with Nats::Grammar.parse: $line, :rule<line>, :actions(Nats::Actions.new: :nats(self)) {
                given .made {
                    when Associative { %!head := $_    }
                    default          { self!handle: $_ }
                }
            } else {
                self!event: (:error(Nats::Error.new: :message("Unknown message from the server: $line")))
            }
            # The socket may have been replaced by the TLS one
            last unless $!buffer;
        }
    }
    $!buffer .= subbuf: $pos if $pos;
}

method !find-newline(UInt $from) {
    my $size = $!buffer.elems;
    my int $i = $from;
    $i++ while $i < $size && $!buffer[$i] != 10;
    $i if $i < $size
}

method !handle(Nats::Data $msg) {
    given $msg.type {
        when "ping" { self!send: "PONG\r\n" }
        when "pong" { try .keep with @!pongs.shift }
        when "err"  { self!handle-error: $msg.data.trim.trans: "'" => "" }
        when "info" { self!handle-info: $msg.data }
    }
}

method !handle-info(%info) {
    $!DEBUG && self!debug: "INFO", to-json %info;
    %!info = |%!info, |%info;
    self!event: (:lame-duck($!connected-to)) if %info<ldm>;
    if $!discover-servers && %info<connect_urls> {
        my @new = %info<connect_urls>
            .map({ URL.new: .contains("://") ?? $_ !! "{ $!connected-to.scheme }://$_" })
            .grep: { .Str eq none @!servers.map: { "{ .scheme }://{ .hostname }:{ .port }" } };
        if @new {
            @!servers.append: @new;
            self!event: (:discovered(@new)) if $!handshake;
        }
    }
    self!shake-hands if $!handshake.defined && !$!handshake && !@!pongs;
}

method !handle-error(Str $message) {
    my $error = Nats::Error.new: :$message;
    return $!handshake.break: $error unless $!handshake;
    self!event: (:$error)
}

method !receive(Nats::Message $msg) {
    %!stats<in-msgs>++;
    %!stats<in-bytes> += $msg.data.bytes;
    $!supplier.emit: $msg;
    with $!lock.protect({ %!subs{$msg.sid} }) -> $sub {
        self!event: (:slow-consumer($sub)) unless $sub.deliver: $msg;
        $!lock.protect: { %!subs{$msg.sid}:delete } if $sub.finished;
    }
}

# Kept when the server answers
method ping(--> Promise) {
    my Promise $pong .= new;
    $!lock.protect: {
        @!pongs.push: $pong;
        self!print: "PING";
    }
    $pong
}

# Kept when the server has received everything that has been published until now
method flush(Real :$timeout = 10 --> Promise) {
    start {
        my $pong = self.ping;
        await Promise.anyof: $pong, Promise.in: $timeout;
        die Nats::Error::Timeout.new: :message("Timeout waiting for the server") unless $pong;
        await $pong
    }
}

# The time, in seconds, that takes to go to the server and back
method rtt(--> Promise) {
    my $start = now;
    self.flush.then: { .result; now - $start }
}

method subscribe(Str $subject, Str :$queue, UInt :$max-messages, UInt :$max-pending = $!max-pending) {
    self!validate: $subject;
    self!validate: $_ with $queue;
    my $sub = Nats::Subscription.new:
        :$subject,
        |(:$queue with $queue),
        :$max-pending,
        :nats(self),
    ;
    $!lock.protect: {
        %!subs{$sub.sid} = $sub;
        self!print: "SUB", $subject, $queue // Empty, $sub.sid if self!online;
    }
    $sub.unsubscribe: :$max-messages if $max-messages;
    $sub
}

my @chars = |("a" .. "z"), |("A" .. "Z"), |("0" .. "9"), "_";

method unique-id { @chars.roll(32).join }
method inbox     { "$!inbox-prefix.$.unique-id" }

# A Supply with the answers. Without an answer it quits with Nats::Error::Timeout or, if there is
# nobody to answer, with Nats::Error::NoResponders. The errors from JetStream are also thrown. With :0max-messages it only ends on the timeout
method request(
    Str  $subject,
         $payload      = "",
    Str  :$reply-to     = self.inbox,
    UInt :$max-messages = 1,
    Bool :$jetstream    = $subject.starts-with('$JS.'),
    Real :$timeout      = $jetstream ?? 5 !! Real,
    *%options
) {
    my $sub = self.subscribe: $reply-to, |(:$max-messages if $max-messages);
    # .supply keeps the responses until someone taps it
    my $responses = $sub.supply;
    self.publish: $subject, $payload, :$reply-to, |%options;
    my $deadline = Promise.in: $_ with $timeout;
    supply {
        my $received = 0;
        whenever $responses {
            if .status || $jetstream || .header: "Nats-Service-Error-Code" { .throw with .error }
            .emit;
            done if ++$received == $max-messages;
            LAST done;
        }
        with $deadline {
            whenever $deadline {
                $sub.unsubscribe;
                die Nats::Error::Timeout.new: :message("Timeout waiting for an answer from $subject")
                    unless $received;
                done
            }
        }
        CLOSE $sub.unsubscribe if !$max-messages || $received < $max-messages;
    }
}

multi method unsubscribe(Nats::Subscription $sub, UInt :$max-messages) {
    self.unsubscribe: $sub.sid, |(:$max-messages with $max-messages)
}

multi method unsubscribe(UInt $sid, UInt :$max-messages) {
    $!lock.protect: {
        with %!subs{$sid} {
            .max-messages = $max-messages if $max-messages;
            if !$max-messages || .finished {
                .done;
                %!subs{$sid}:delete;
            }
            self!print: "UNSUB", $sid, $max-messages || Empty if self!online;
        }
    }
}

# Options that are sent to JetStream as headers
constant %HEADERS = %(
    :msg-id<Nats-Msg-Id>,
    :expected-stream<Nats-Expected-Stream>,
    :expected-last-seq<Nats-Expected-Last-Sequence>,
    :expected-last-subject-seq<Nats-Expected-Last-Subject-Sequence>,
    :expected-last-msg-id<Nats-Expected-Last-Msg-Id>,
    :ttl<Nats-TTL>,
    :rollup<Nats-Rollup>,
    :incr<Nats-Incr>,
    :schedule<Nats-Schedule>,
    :schedule-target<Nats-Schedule-Target>,
    :schedule-source<Nats-Schedule-Source>,
    :schedule-ttl<Nats-Schedule-TTL>,
    :schedule-time-zone<Nats-Schedule-Time-Zone>,
    :schedule-rollup<Nats-Schedule-Rollup>,
);

method publish(
    Str  $subject,
         $payload is copy = "",
    Str  :$reply-to,
         :%headers is copy,
    Bool :$ack = False,
    Real :$timeout = 5,
    *%options
) {
    %headers{ %HEADERS{.key} } = .value for %options.grep: { .value.defined && %HEADERS{.key} };
    return self.request: $subject, $payload, :%headers, :$timeout, :jetstream if $ack;

    self!validate: $subject;
    self!validate: $_ with $reply-to;
    $payload //= "";
    my $to   = $!js-domain ?? $subject.subst: /^ '$JS.API.' /, "\$JS.$!js-domain.API." !! $subject;
    my $size = $payload ~~ Blob ?? $payload.bytes !! $payload.Str.encode.bytes;
    my $head = %headers ?? headers-block %headers !! "";
    my $head-size = $head.encode.bytes;
    die Nats::Error.new: :message("The payload is bigger than the server accepts ({ %!info<max_payload> } bytes)")
        if %!info<max_payload> && $size + $head-size > %!info<max_payload>;

    %!stats<out-msgs>++;
    %!stats<out-bytes> += $size;
    my $line = %headers
        ?? ("HPUB", $to, $reply-to // Empty, $head-size, $head-size + $size)
        !! ("PUB",  $to, $reply-to // Empty, $size);
    self!print: |$line, :payload($head ?? $payload ~~ Blob ?? $head.encode ~ $payload !! $head ~ $payload !! $payload)
}

sub headers-block(%headers) {
    my @lines = %headers.kv.map: -> $key, $value { |$value.list.map: { "$key: $_" } }
    die Nats::Error.new: :message("Headers can't have line breaks") if @lines.first: /\v/;
    ("NATS/1.0", |@lines).join("\r\n") ~ "\r\n\r\n"
}

# Publishes all the messages or none of them. Each one is a list with the same arguments
# as publish, or just a subject => payload. The stream must have :allow-atomic
method publish-batch(*@messages, Real :$timeout = 5) {
    my $id = self.unique-id;
    for @messages.kv -> $i, $message {
        my \args = $message ~~ Pair ?? \($message.key, $message.value) !! $message.Capture;
        my $last = $i == @messages.end;
        my %headers =
            |(args<headers> // %()),
            :Nats-Batch-Id($id),
            :Nats-Batch-Sequence($i + 1),
            |(:Nats-Batch-Commit(1) if $last);
        # The first one is answered too, so the errors are known as soon as possible
        my $ack = self.publish: |args.list, |args.hash, :%headers, :ack($i == 0 || $last), :$timeout;
        return $ack if $last;
        await $ack unless $i;
    }
}

my class Transaction {
    has @.messages;
    method publish(|c) { @!messages.push: c }
}

# Everything the block publishes in what it receives is stored, or nothing is. If the
# block dies nothing is sent. The stream must have :allow-atomic
method transaction(&block, |c --> Supply) {
    given Transaction.new {
        block $_;
        .messages ?? self.publish-batch: |.messages, |c !! Supply.from-list
    }
}

# About the JetStream of this account
method account-info { self.request: '$JS.API.INFO', :5timeout }

# The streams, or only the ones that have this :subject
method streams(Str :$subject) {
    paged(self, '$JS.API.STREAM.LIST', "streams", :$subject).map: {
        Nats::Stream.new: :nats(self), |from-api .<config>
    }
}

method stream-names(Str :$subject) { paged self, '$JS.API.STREAM.NAMES', "streams", :$subject }

method stream($name, *@subjects, |c) {
    Nats::Stream.new: :nats(self), :$name, |(:@subjects if @subjects), |c
}

method kv(Str $bucket, |c) { Nats::KV.new: :nats(self), :$bucket, |c }

method object-store(Str $bucket, |c) { Nats::ObjectStore.new: :nats(self), :$bucket, |c }

method service(Str $name, |c) { Nats::Service.new: :nats(self), :$name, |c }

# The running services that answered before the timeout. The verb can be PING, INFO or STATS
method services(Str $name?, Str $id?, Str :$verb = "PING", Real :$timeout = 1 --> Supply) {
    self.request(join(".", '$SRV', $verb, |($name with $name), |($id with $id)), :$timeout, :0max-messages).map: *.json
}

method !validate(Str $subject) {
    die Nats::Error.new: :message("Invalid subject: '$subject'")
        if !$subject || $subject.contains(/\s/) || $subject.starts-with(".") || $subject.ends-with(".") || $subject.contains: ".."
}

method !in(|c) {
    self!debug(">>", |c)
}

method !out(|c) {
    self!debug("<<", |c)
}

method !debug(*@msg) {
    note @msg.map(*.gist).join: " " if $!DEBUG
}

method !online { $!status eq "connected" | "draining" }

method !print(*@msg, :$payload) {
    my $line = "{ @msg.join: " " }\r\n";
    self!out: $line.trim-trailing;
    my $data = do given $payload {
        when Blob    { $line.encode ~ $_ ~ "\r\n".encode }
        when Any:D   { "$line$_\r\n" }
        default      { $line }
    }
    $!lock.protect: {
        if self!online                { self!send: $data }
        elsif $!status eq "closed"    { die Nats::Error::Closed.new: :message("The connection is closed") }
        else                          { self!keep-for-later: $data }
    }
}

method !keep-for-later($data) {
    die Nats::Error.new: :message("Not connected and the reconnect buffer is full")
        if ([+] ($data, |@!offline).map: { $_ ~~ Blob ?? .bytes !! .chars }) > $!reconnect-buffer;
    @!offline.push: $data
}

method !send($data) {
    $!lock.protect: { $data ~~ Blob ?? $!socket.write: $data !! $!socket.print: $data }
}

=begin pod

=head1 NAME

Nats - client for NATS

=head1 SYNOPSIS

=begin code :lang<raku>
use Nats;

given Nats.new {
    react whenever .start {
        whenever .subscribe("bla.ble.bli").supply {
            say "Received: { .payload }";
        }
    }
}
=end code

=begin code :lang<raku>
use Nats::Client;
use Nats::Subscriptions;

my $subscriptions = subscriptions {
    subscribe -> "bla", $ble, "bli" {
        say "payload: ", message.payload;
        message.?reply-json: { :status<ok>, :$ble };
    }
}

my $server = Nats::Client.new: :$subscriptions;
$server.start;

react whenever signal(SIGINT) { $server.stop; exit }
=end code

=head1 DESCRIPTION

Nats is a Raku client for the NATS messaging system. It supports
core NATS (PUB/SUB, request-reply) and JetStream persistent streams.

=head1 METHODS

=head2 new

=begin code :lang<raku>
my $nats = Nats.new: :servers[@urls];
=end code

Options:
=item C<:servers> — array of NATS URLs (default: C<nats://127.0.0.1:4222>)
=item Debug output: set the C<NATS_DEBUG> environment variable to enable

=head2 start

=begin code :lang<raku>
await $nats.start;
=end code

Connects to the NATS server and begins processing messages.
Returns a Promise kept on connection.

=head2 publish

=begin code :lang<raku>
$nats.publish: $subject, $payload;
$nats.publish: $subject, $payload, :reply-to($inbox);
$nats.publish: $subject, $payload, :headers(%headers);
$nats.publish: $subject, $payload, :ack, :msg-id($id), :timeout(10);
=end code

Publishes a message to a subject.

Options:
=item C<:reply-to> — reply subject for request-reply patterns
=item C<:headers> — Hash of NATS headers (uses HPUB protocol)
=item C<:ack> — enable JetStream publish-with-ack (returns C<Nats::Message> or Nil)
=item C<:msg-id> — deduplication ID (requires :ack)
=item C<:timeout> — ack timeout in seconds (default: 5)

With C<:headers>, the method uses HPUB (headers publish) which correctly
counts both header block size and total size in bytes for UTF-8 payloads.

=head2 subscribe

=begin code :lang<raku>
my $sub = $nats.subscribe: "foo.>";
my $sub = $nats.subscribe: "bar", :queue<workers>;
my $sub = $nats.subscribe: "baz", :max-messages(10);
=end code

Creates a subscription. Returns a C<Nats::Subscription>.

Options:
=item C<:queue> — queue group name
=item C<:max-messages> — auto-unsubscribe after N messages

=head2 request

=begin code :lang<raku>
my $supply = $nats.request: "ping", "hello", :headers(%h);
my $supply = $nats.request: "ping", "hello", :timeout(5);
=end code

Publishes a request and returns a Supply of response messages.
A unique inbox is auto-generated for the reply subject.

Options:
=item C<:headers> — Hash of NATS headers
=item C<:max-messages> — maximum responses to collect (default: 1)
=item C<:timeout> — seconds to wait before auto-unsubscribing if no response arrives

=head2 unsubscribe

=begin code :lang<raku>
$nats.unsubscribe: $sub;
$nats.unsubscribe: $sid, :max-messages(5);
=end code

Unsubscribes a subscription by object or SID.

=head2 stream

=begin code :lang<raku>
my $stream = $nats.stream: 'mystream', :subjects['foo.>'];
=end code

Creates a C<Nats::Stream> object for JetStream operations.

=head1 JetStream

See C<Nats::JetStream> for stream and consumer management.

=begin code :lang<raku>
use Nats::JetStream;

my $stream = $nats.stream: 'mystream', :subjects['foo.>'];
await $stream.create;
my $consumer = $stream.consumer: 'myconsumer';
await $consumer.create-named;

react whenever $consumer.msgs(:batch, :no-wait) {
    say .payload;
    .?ack;
}
=end code

=head1 AUTHOR

Fernando Corrêa de Oliveira <fco@cpan.org>

=head1 LICENSE

Artistic License 2.0.

=end pod
