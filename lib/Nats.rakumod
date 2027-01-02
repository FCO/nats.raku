use Nats::Adverbs;

# So everyone who uses Nats has the subscripts with adverbs
sub EXPORT { %( '&postcircumfix:<{ }>' => &postcircumfix:<{ }> ) }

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
use Nats::FastBatch;
use Nats::Workarounds;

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

# TLS, with the options of IO::Socket::Async::SSL (:ca-file, :insecure...), :certificate-file and :private-key-file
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
has          %.bucket-types;
has          @!offline;
has UInt     $!offline-size = 0;
has          @!together;
has Bool     $!together  = False;
has Promise  $!start;
has Promise  $!handshake;
has Promise  @!pongs;
has Promise  @!pings;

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
    my $plain   = $!socket but Nudgeable;
    my %options = %!tls-options;
    my $class   = SSL;
    with %options<certificate-file>:delete -> $certificate {
        require Nats::Crypto <&with-certificate>;
        $class = with-certificate SSL, $certificate, %options<private-key-file>:delete // $certificate;
    }
    $!socket = await $class.upgrade-client: $plain, :$host, |%options;
    $plain.nudge;
    $!secure = True;
}

method !listen {
    my $socket = $!socket;
    # Each socket has its own, the previous one may still be reading when it's replaced
    my Buf $buffer .= new;
    my %head;
    # The INFO may arrive before .tap returns
    $socket.Supply(:bin).tap:
        {
            my $*SOCKET = $socket;
            self!read: $_, $buffer, %head if $socket === $!socket
        },
        tap  => { $!tap = $_ },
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
        # Stopped while it was connecting
        die Nats::Error::Closed.new: :message("The connection is closed") if $!status eq "closed";
        for %!subs.values.sort: *.sid {
            self!send: "SUB { (.subject, .queue // Empty, .sid).join: " " }\r\n";
            self!send: "UNSUB { .sid } { .max-messages - .delivered }\r\n" if .max-messages;
        }
        self!send: $_ for @!offline;
        @!offline = ();
        $!offline-size = 0;
        $!status  = "connected";
        self!send-ping: $_ for @!pings.splice;
        $!pinger  = Supply.interval($!ping-interval, $!ping-interval).tap: { try self!check-connection } if $!ping-interval > 0;
    }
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
        # The end of the previous socket may only arrive now
        return unless $socket === $!socket;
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
    for $!lock.protect({ @!pings.splice }) { .break: Nats::Error::Closed.new: :message("The connection is closed") }
    .done for %!subs.values;
    %!subs = ();
    self!event: (:closed);
}

# Handles everything that has already arrived, sends everything that is
# waiting to be sent and closes the connection
multi method drain(--> Promise) {
    start {
        # If it's reconnecting it waits for the new connection
        $!lock.protect: { $!status = "draining" if $!status eq "connected" }
        LEAVE self!close;
        await %!subs.values.map: { self.drain: $_ };
        await self.flush;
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

method !read($chunk, Buf $buffer, %head) {
    $buffer.append: $chunk ~~ Blob ?? $chunk !! $chunk.encode;
    my $pos = 0;
    loop {
        if %head {
            last if $buffer.elems < $pos + %head<size> + 1;
            my $data = $buffer.subbuf: $pos, %head<size>;
            $pos += %head<size>;
            # The payload is followed by the end of the line
            last $pos -= %head<size> if $buffer[$pos] == 13 && $buffer.elems < $pos + 2;
            $pos += $buffer[$pos] == 13 ?? 2 !! 1;
            my %message = %head;
            %head = ();
            self!receive: Nats::Message.new: |%message, :$data, :nats(self);
        } else {
            my $end = find-newline($buffer, $pos) // last;
            my $line = $buffer.subbuf($pos, $end - $pos).decode("utf8-c8").trim-trailing;
            $pos = $end + 1;
            self!in: $line;
            next unless $line;
            with Nats::Grammar.parse: $line, :rule<line>, :actions(Nats::Actions.new: :nats(self)) {
                given .made {
                    when Associative { %head = $_      }
                    default          { self!handle: $_ }
                }
            } else {
                self!event: (:error(Nats::Error.new: :message("Unknown message from the server: $line")))
            }
        }
    }
    $buffer.splice: 0, $pos if $pos;
}

sub find-newline(Buf $buffer, UInt $from) {
    my $size = $buffer.elems;
    my int $i = $from;
    $i++ while $i < $size && $buffer[$i] != 10;
    $i if $i < $size
}

method !handle(Nats::Data $msg) {
    # It may have been replaced since the read began, and this isn't about the new one
    return unless $*SOCKET === $!socket;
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
            .map({ self!with-credentials: URL.new: .contains("://") ?? $_ !! "{ $!connected-to.scheme }://$_" })
            .grep: { .&address eq none @!servers.map: &address };
        if @new {
            @!servers.append: @new;
            self!event: (:discovered(@new)) if $!handshake;
        }
    }
    self!shake-hands if $!handshake.defined && !$!handshake && !@!pongs;
}

sub address($_) { "{ .scheme }://{ .hostname.split("@").tail }:{ .port // 4222 }" }

# The servers of a cluster share the credentials that came on the URL
method !with-credentials(URL $url) {
    given $!connected-to {
        $url.clone: :username(.username), :password(.password), :hostname(join "@", $!url-token // Empty, $url.hostname)
    }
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
        when self!online          { self!send-ping: $pong }
        when $!status eq "closed" { die Nats::Error::Closed.new: :message("The connection is closed") }
        # A pong before the handshake would be taken as the end of it
        @!pings.push: $pong
    }
    $pong
}

method !send-ping(Promise $pong) {
    @!pongs.push: $pong;
    self!print: "PING"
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
    my $sub;
    self!together: {
        $sub = self.subscribe: $reply-to, |(:$max-messages if $max-messages);
        self.publish: $subject, $payload, :$reply-to, |%options;
    }
    # .supply keeps the responses until someone taps it
    my $responses = $sub.supply;
    my $deadline = Promise.in: $_ with $timeout;
    supply {
        my $received = 0;
        whenever $responses {
            if .status || $jetstream || .header: "Nats-Service-Error-Code" { .throw with .error }
            .emit;
            done if ++$received == $max-messages;
            LAST {
                die Nats::Error::Closed.new: :message("The connection was closed before the answer from $subject") unless $received;
                done
            }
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

    $!lock.protect: {
        %!stats<out-msgs>++;
        %!stats<out-bytes> += $size;
    }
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

# A message on a list is a subject => payload or the arguments of publish
sub arguments($_) { $_ ~~ Pair ?? \(.key, .value) !! .Capture }

# Publishes all the messages or none of them. Each one is a list with the same arguments
# as publish, or just a subject => payload. The stream must have :allow-atomic
method publish-batch(*@messages, Real :$timeout = 5) {
    my $id = self.unique-id;
    for @messages.kv -> $i, $message {
        my \args = arguments $message;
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

# For a lot of messages: they are stored while they are published, as fast as the stream can handle. They
# come from a block, a supply or a list, that may be lazy, as on publish-batch. Emits the Nats::FastBatch when
# everything is stored. The stream must have :allow-batched
multi method publish-fast(&block, *%options --> Supply) is default {
    emit-when Nats::FastBatch.new(:nats(self), |%options).run: &block
}

multi method publish-fast(Supply $messages, *%options --> Supply) is default {
    # It starts to listen right now, and keeps what comes while the batch waits for the server
    my $waiting = $messages.Channel;
    self.publish-fast: |%options, -> $batch { $batch.publish: |.&arguments for $waiting.list }
}

multi method publish-fast(+messages, *%options --> Supply) {
    self.publish-fast: |%options, -> $batch { $batch.publish: |.&arguments for messages }
}

# About the JetStream of this account
method account-info { self.request: '$JS.API.INFO', :5timeout }

# The streams, or only the ones that have this :subject
method streams(Str :$subject) {
    paged(self, '$JS.API.STREAM.LIST', "streams", :$subject).map: {
        Nats::Stream.new: :nats(self), :!creates, |from-api .<config>
    }
}

method stream-names(Str :$subject) { paged self, '$JS.API.STREAM.NAMES', "streams", :$subject }

method stream($name, *@subjects, |c) {
    Nats::Stream.new: :nats(self), :$name, |(:@subjects if @subjects), |c
}

method kv(Str $bucket, |c) { Nats::KV[$bucket, :nats(self)].new: |c }

method object-store(Str $bucket, |c) { Nats::ObjectStore[$bucket, :nats(self)].new: |c }

method service(Str $name, |c) { Nats::Service.new: :nats(self), :$name, |c }

# The running services that answered before the timeout, maybe none. The verb can be PING, INFO or STATS
method services(Str $name?, Str $id?, Str :$verb = "PING", Real :$timeout = 1 --> Supply) {
    my $answers = self.request: join(".", '$SRV', $verb, |($name with $name), |($id with $id)), :$timeout, :0max-messages;
    supply whenever $answers {
        .json.&emit;
        QUIT { when Nats::Error::NoResponders | Nats::Error::Timeout { done } }
    }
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
    my $size = $data ~~ Blob ?? $data.bytes !! $data.chars;
    die Nats::Error.new: :message("Not connected and the reconnect buffer is full")
        if $!offline-size + $size > $!reconnect-buffer;
    $!offline-size += $size;
    @!offline.push: $data
}

method !send($data) {
    $!lock.protect: {
        return @!together.push: $data if $!together;
        $data ~~ Blob ?? $!socket.write: $data !! $!socket.print: $data
    }
}

# Sends everything in a single write, many small ones would wait for the TCP acks
method !together(&block) {
    $!lock.protect: {
        $!together = True;
        LEAVE {
            $!together = False;
            my @data = @!together.splice;
            self!send: @data.grep(Blob) ?? [~] @data.map({ $_ ~~ Blob ?? $_ !! .encode }) !! @data.join if @data;
        }
        block
    }
}

=begin pod

=head1 NAME

Nats - NATS client for Raku with JetStream support

=head1 SYNOPSIS

=begin code :lang<raku>
use Nats;

given Nats.new {
    react whenever .start {
        whenever .subscribe: "bla.ble.bli" {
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

    service "calc", :version<1.0.0>, {
        endpoint -> "sum", Int $a, Int $b { $a + $b }
    }
}

my $server = Nats::Client.new: :$subscriptions;
$server.start;

react whenever signal(SIGINT) { $server.stop; exit }
=end code

=head1 DESCRIPTION

Nats is a Raku client for the NATS messaging system: publish and subscribe, request and
reply, JetStream, Key-Value, Object Store and Services.

Everything that waits for the server is a C<Supply> or a C<Promise>, so C<await>, C<react>
and C<whenever> work everywhere. Subscriptions, consumers, buckets and endpoints can be given
directly to a C<whenever>. Every time is in seconds.

=head1 CONNECTION

=begin code :lang<raku>
my $nats = Nats.new: :servers<nats://one:4222 nats://two:4222>, :name<my-app>;
await $nats.start;
=end code

Without C<:servers> it uses the C<NATS_URL> environment variable or C<nats://127.0.0.1:4222>.
The URLs can be C<nats://>, C<tls://>, C<ws://> or C<wss://>. C<NATS_DEBUG> shows what is going on.

=item C<:user>, C<:password>, C<:token>, C<:nkey> (the seed), C<:jwt>, C<:creds> (a file): authentication. The first three and the C<:jwt> can also be a block, called on each connection
=item C<:tls>, C<:tls-first>, C<:tls-options>: TLS, it needs C<IO::Socket::Async::SSL> installed. The options go to it: C<:ca-file>, C<:insecure>... For a client certificate use C<:certificate-file> and C<:private-key-file>
=item C<:!reconnect>, C<:max-reconnects> (-1 is forever), C<:reconnect-wait>, C<:reconnect-jitter>, C<:reconnect-buffer>, C<:retry-connect>: what to do when it loses the connection. What is published meanwhile is sent after the reconnection
=item C<:connect-timeout>, C<:ping-interval>, C<:max-pings-out>: when to give up on a server
=item C<:!randomize>, C<:!discover-servers>: how to choose the server
=item C<:!echo>, C<:max-pending>, C<:inbox-prefix>, C<:js-domain>, C<:verbose>, C<:pedantic>

C<.status>, C<.info>, C<.stats> and C<.connected-to> tell how the connection is, and C<.events>
is a C<Supply> of what happens to it:

=begin code :lang<raku>
whenever $nats.events {
    when *.key eq "reconnected" { say "back on { .value }" }
    when *.key eq "error"       { note .value              }
}
=end code

The events are C<connected>, C<disconnected>, C<reconnected>, C<closed>, C<error>, C<lame-duck>,
C<slow-consumer> and C<discovered>.

=item C<.stop> closes the connection
=item C<.drain> closes it after handling everything that has already arrived
=item C<.flush> is kept when the server has received everything that was sent
=item C<.rtt> is how long the server takes to answer
=item C<.force-reconnect> goes to another connection

=head1 PUBLISH AND SUBSCRIBE

=begin code :lang<raku>
$nats.publish: "foo", "payload";
$nats.publish: "foo", $blob, :headers{ :Some<header> }, :reply-to<bar>;

whenever $nats.subscribe: "foo.*", :queue<workers> {
    say .subject, .header("Some"), .payload;   # also .data (Blob), .json and .headers
}

my $sub = $nats.subscribe: "foo.>", :10max-messages;
$sub.supply.tap: { ... };
$sub.unsubscribe;                              # or await $sub.drain
=end code

=head2 request

=begin code :lang<raku>
say (await $nats.request: "ping", "hello", :2timeout).json;
$nats.request("who", :0max-messages, :1timeout).tap: { .payload.say };
=end code

A C<Supply> with the answers, by default only one. With C<:0max-messages> it gets everything that
arrives before the timeout. It quits with C<Nats::Error::NoResponders>, C<Nats::Error::Timeout>
or, if the answer is an error from a service, C<Nats::Error::Service>.

On the other side, a message that expects an answer has C<.reply>, C<.reply-json> and C<.reply-error>.

=head1 SUBSCRIPTIONS

C<Nats::Subscriptions> exports C<subscriptions>, where the signature of each block says the
subject. The types are checked and the message is in C<message>. Its documentation has the details.

=begin code :lang<raku>
subscriptions {
    subscribe -> "orders", Int $id, "created" { ... }  # orders.*.created
    subscribe -> "logs", *@path               { ... }  # logs.>
    subscribe :queue<workers>, -> "jobs", $   { ... }

    # from a consumer of a stream, acked when the block ends
    subscribe :stream<orders>, :durable<worker>, :transaction, -> "orders", Int $id { ... }
}
=end code

=head1 SERVICES

A service answers requests, can be found by the other clients and has statistics.

=begin code :lang<raku>
service "calc", :version<1.0.0>, :description("Some math"), {
    endpoint -> "sum", Int $a, Int $b { $a + $b }    # sum.*.*
    endpoint "total", { .json.sum }                  # total
    group "v2", {
        endpoint -> "sum", *@numbers { @numbers.sum } # v2.sum.>
    }
}
=end code

What the block returns is the answer: a C<Str> or a C<Blob> as it is, and anything else as JSON. With a
C<Promise> it answers when it's kept and with a C<Supply> it answers each value. If it dies, the
one who asked gets a C<Nats::Error::Service>; throw one to choose the C<:code>. If an argument in
the subject doesn't fit the block's signature, the one who asked gets a C<Nats::Error::Service> with
code 400 (NATS leaves the numbers up to the service; we borrow HTTP's "bad request"). If the block uses
C<message.reply>, what it returns is ignored.

The instances of a service share the requests. C<:queue> changes the group and with C<:!queue>
all of them answer.

Without C<Nats::Subscriptions> the same is as follows. The service is already started, with C<:!start> it waits
for a C<.start>:

=begin code :lang<raku>
my $service = $nats.service: "calc", :version<1.0.0>;
$service.endpoint: -> "sum", Int $a, Int $b { $a + $b };
$service.group("v2").endpoint: "total", { .json.sum };

whenever $service.endpoint: "echo" { .reply: .payload }

say $service.stats;
await $service.stop;                                 # after answering what has already arrived
=end code

=head2 Using a service

For who uses it, a service is only a subject that answers, so it's a C<.request> like any other, no matter
in which language the service was written. The arguments of a route go in the subject, and the others in
the payload:

=begin code :lang<raku>
use Nats;
use JSON::Fast;

my $nats = Nats.new;
await $nats.start;

say (await $nats.request: "sum.1.2", :2timeout).json;                     # 3
say (await $nats.request: "total", to-json([1, 2, 3]), :2timeout).json;   # 6
say (await $nats.request: "v2.sum.1.2.3", :2timeout).json;                # 6, from the group v2
=end code

The name of the service isn't part of the subject. Without a C<:timeout> it waits for the answer forever.

It's a C<Supply>, so it also works with C<whenever>. If the endpoint answers many times, C<:max-messages>
says how many answers to wait for:

=begin code :lang<raku>
react {
    whenever $nats.request: "sum.1.2", :2timeout { say .json }
    whenever $nats.request: "countdown", :3max-messages, :2timeout { say .json }   # an endpoint that answers 3 times
}
=end code

When something goes wrong it throws, or quits if it's on a C<whenever>:

=begin code :lang<raku>
{
    say (await $nats.request: "sum.a.b", :2timeout).json;
    CATCH {
        when Nats::Error::Service      { note "{ .code }: { .message }" } # the service answered an error
        when Nats::Error::NoResponders { note "it isn't running"        }
        when Nats::Error::Timeout      { note "it took too long"        }
    }
}

react whenever $nats.request: "sum.a.b", :2timeout {
    say .json;
    QUIT { when Nats::Error::Service { note "{ .code }: { .message }" } }
}
=end code

C<.services> finds the services that are running. It's a C<Supply> with a hash for each instance that
answers before the C<:timeout>, 1 second by default:

=begin code :lang<raku>
say "{ .<name> } { .<version> } { .<id> }" for $nats.services.list;       # all of them

with await $nats.services("calc", :verb<INFO>).head {                     # the first one to answer
    say .<description>;
    say "{ .<name> }: { .<subject> }" for .<endpoints>.list;              # what it's possible to request
}

for $nats.services("calc", :verb<STATS>, :3timeout).list {
    say "{ .<id> }: { .<endpoints>.map(*.<num_requests>).sum } requests";
}
=end code

The C<:verb> can be C<PING> (the default), C<INFO> or C<STATS>, and with an id after the name only that
instance answers. If there is none running it's empty.

=head1 JETSTREAM

=begin code :lang<raku>
react whenever $nats.start {
    whenever $nats.stream("orders", "orders.>", :max-age(3600)).consumer: "worker", :ack-wait(60) {
        say .payload;
        .ack
    }
}
=end code

Listening to a stream, or to one of its consumers, creates what doesn't exist yet. The stream is only created
if it has subjects, with just the name it has to exist already. If it exists with a different configuration
it quits with a C<Nats::Error::API>. To create it without listening, for example to publish, use C<.create>.

The attributes of C<Nats::Stream> and C<Nats::Consumer> are the options from the server, in
kebab-case. The ones inside of another option too, like C<:consumer-limits{ :5max-ack-pending }>.

=head2 Publishing

=begin code :lang<raku>
await $nats.publish: "orders.1", "...", :ack;        # quits if it wasn't stored
$nats.publish: "orders.1", "...", :ack, :msg-id<1>, :10expected-last-seq, :60ttl;

await $nats.transaction: {                           # everything or nothing
    .publish: "orders.1", "...";
    .publish: "orders.2", "...";
}
=end code

C<transaction> needs a server 2.12 and a stream with C<:allow-atomic>. C<.publish-batch> does the same with a list.

For a lot of messages there is C<.publish-fast>. They are stored while they are published, and it goes as fast as the
stream can handle. It needs a server 2.14 and a stream with C<:allow-batched>.

=begin code :lang<raku>
await $nats.publish-fast: -> $batch {                # waits for the server when it's too far behind
    $batch.publish: "metrics.$_", rand for ^100_000
}
await $nats.publish-fast: $supply.map: { "metrics.cpu" => $_ }
await $nats.publish-fast: @lines.map: { "logs" => $_ }
=end code

It emits a C<Nats::FastBatch> when everything is stored. If a message gets lost or is refused the batch ends there
and it quits with a C<Nats::Error::Batch>, whose C<.count> says how many were stored. With C<:gaps-ok> it goes on, and
they are on C<.gaps> and C<.errors>. The other options are C<:flow> (at most how many messages for each ack: 100),
C<:outstanding> (how many acks can be missing, from 1 to 3: 2) and C<:timeout> (5 seconds).

=head2 Nats::Stream

=item C<.create>, C<.update>, C<.delete>, C<.info>, C<.purge: :$filter, :$seq, :$keep>
=item C<.msg: $seq>, C<.msg: :last($subject)>, C<.msg: :next($subject)>, C<.msgs>, C<.delete-msg: $seq>
=item C<.supply>: the messages in order and without acks. If something gets lost it starts again from there
=item C<.stored>: only the messages that are already there
=item C<.consumer: $name>, C<.consumers>, C<.consumer-names>. Without a name the consumer is ephemeral

C<$nats.streams>, C<$nats.stream-names> and C<$nats.account-info> are about the whole account.

=head2 Nats::Consumer

=item C<.supply>: keeps asking for messages, or receives them if it has a C<:deliver-subject>
=item C<.fetch: 10, :5expires>, C<.fetch: 10, :no-wait>, C<.next>: only some messages
=item listening to a consumer creates it if it doesn't exist, C<.create> is to create it before that. If it already exists it continues from where it was: with only the name it's used as it is, and with different options it quits with a C<Nats::Error::API> instead of changing it. An explicit C<.create> changes it
=item C<.create>, C<.update>, C<.delete>, C<.info>, C<.pause: $seconds>, C<.resume>, C<.reset>, C<.unpin>

=head2 Acks

=begin code :lang<raku>
whenever $consumer {
    .transaction: { save .json }
}
=end code

C<.transaction> acks if the block ends well and naks if it dies, after C<:delay> seconds. While it
runs, it asks for more time every C<:keep-alive> seconds. The exception goes on.

By hand: C<.ack>, C<await .ack: :sync>, C<.ack-next>, C<.nak: :5delay>, C<.in-progress>, C<.term: "reason"> and C<.metadata>.

=head1 KEY-VALUE

=begin code :lang<raku>
my %kv := await $nats.kv("config", :5history).create;

%kv<color> = "red";
say %kv<color>;
%kv<color>:delete;
.say for %kv;

whenever %kv { say "{ .key } is now { .value }" }    # the current values and every change
=end code

The variable can also be the bucket. The connection comes from C<:nats> or from C<$*NATS>, on the first use:

=begin code :lang<raku>
my $*NATS = $nats;

my %kv is Nats::KV["config", :5history];
await %kv.create;                                    # only if it can be missing

my %other := Nats::KV[$name, :$nats].new;            # when the name is on a variable
=end code

After an C<is>, Raku reads what is between the brackets while it compiles. So the name has to be already known
there, and C<:$nats> only works with a variable of the main program, on recent Rakudos. Everywhere else use
C<$*NATS> or C<:=>.

The name and the connection are part of the type, that's also the one of what C<.kv> returns:

=begin code :lang<raku>
$nats.kv("config") ~~ Nats::KV["config", :$nats];    # True
$nats.kv("config") ~~ $other-nats.kv("config");      # False
$nats.kv("config") ~~ Nats::KV["config"];            # is it from $*NATS? Without a $*NATS any connection is ok

sub setup($kv where Nats::KV["config"]) { ... }
=end code

A bucket keeps the connection that C<$*NATS> had when it was created, even if C<$*NATS> changes later. Recent
Rakudos create the variable of an C<is> when they enter its block, so if C<$*NATS> is only set after that, as on
the main program, it's the one of the first use.

The subscripts accept the options of C<.get>, C<.put> and C<.delete>:

=begin code :lang<raku>
say %kv<color>:3revision;                            # the value of the revision 3
%kv<color>:new = "blue";                             # only if it doesn't exist
%kv<color>:3revision = "green";                      # only if the revision 3 is still the last one
%kv<color>:60ttl = "yellow";                         # expires after 60 seconds
%kv<color>:delete:purge;                             # its history too
=end code

The C<:ttl> needs a bucket with C<:limit-marker-ttl> and, if it has a C<:history>, that's also the minimum.

=item C<.get: $key, :$revision> gives an entry, with C<.value>, C<.data>, C<.json>, C<.revision> and C<.created>
=item C<.put: $key, $value> gives the revision. C<:new> only creates, C<:revision> only if nobody has changed it and C<:ttl> makes it expire
=item C<.delete>, C<.purge>, C<.purge-deletes>, C<.keys: "a.*">, C<.entries: $key> (its history)
=item C<.supply: "a.*", :history, :updates-only, :ignore-deletes, :meta-only>
=item C<.create>, C<.update>, C<.destroy>, C<.info>

=head1 OBJECT STORE

=begin code :lang<raku>
my %files := await $nats.object-store("files").create;

%files.put: "photo.jpg".IO;
%files.put: "notes", "some text", :description<bla>;
say %files.slurp: "notes";
%files.download: "photo.jpg", "/tmp/photo.jpg";
%files.get("photo.jpg").tap: { ... };                # one chunk at a time
=end code

=item C<%files<name>> is a C<Blob> with the content, and C<%files<name>:!bin> a C<Str>. Assigning accepts the options of C<.put>: C<< %files<name>:description<bla> = "..." >>
=item C<.info: $name>, C<.list>, C<.update-info>, C<.link>, C<.delete>, C<.supply> (the changes)
=item C<.create>, C<.update>, C<.seal>, C<.destroy>
=item C<my %files is Nats::ObjectStore["files"]> gives the store, like C<Nats::KV>

=head1 AUTHOR

Fernando Corrêa de Oliveira <fco@cpan.org>

=head1 LICENSE

Artistic License 2.0.

=end pod
