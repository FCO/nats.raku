[![Actions Status](https://github.com/FCO/nats.raku/actions/workflows/test.yml/badge.svg)](https://github.com/FCO/nats.raku/actions)

NAME
====

Nats - NATS client for Raku with JetStream support

SYNOPSIS
========

```raku
use Nats;

given Nats.new {
    react whenever .start {
        whenever .subscribe: "bla.ble.bli" {
            say "Received: { .payload }";
        }
    }
}
```

```raku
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
```

DESCRIPTION
===========

Nats is a Raku client for the NATS messaging system: publish and subscribe, request and reply, JetStream, Key-Value, Object Store and Services.

Everything that waits for the server is a `Supply` or a `Promise`, so `await`, `react` and `whenever` work everywhere. Subscriptions, consumers, buckets and endpoints can be given directly to a `whenever`. Every time is in seconds.

CONNECTION
==========

```raku
my $nats = Nats.new: :servers<nats://one:4222 nats://two:4222>, :name<my-app>;
await $nats.start;
```

Without `:servers` it uses the `NATS_URL` environment variable or `nats://127.0.0.1:4222`. The URLs can be `nats://`, `tls://`, `ws://` or `wss://`. `NATS_DEBUG` shows what is going on.

  * `:user`, `:password`, `:token`, `:nkey` (the seed), `:jwt`, `:creds` (a file): authentication. The first three and the `:jwt` can also be a block, called on each connection

  * `:tls`, `:tls-first`, `:tls-options`: TLS, it needs `IO::Socket::Async::SSL` installed. The options go to it: `:ca-file`, `:insecure`... For a client certificate use `:certificate-file` and `:private-key-file`

  * `:!reconnect`, `:max-reconnects` (-1 is forever), `:reconnect-wait`, `:reconnect-jitter`, `:reconnect-buffer`, `:retry-connect`: what to do when it loses the connection. What is published meanwhile is sent after the reconnection

  * `:connect-timeout`, `:ping-interval`, `:max-pings-out`: when to give up on a server

  * `:!randomize`, `:!discover-servers`: how to choose the server

  * `:!echo`, `:max-pending`, `:inbox-prefix`, `:js-domain`, `:verbose`, `:pedantic`

`.status`, `.info`, `.stats` and `.connected-to` tell how the connection is, and `.events` is a `Supply` of what happens to it:

```raku
whenever $nats.events {
    when *.key eq "reconnected" { say "back on { .value }" }
    when *.key eq "error"       { note .value              }
}
```

The events are `connected`, `disconnected`, `reconnected`, `closed`, `error`, `lame-duck`, `slow-consumer` and `discovered`.

  * `.stop` closes the connection

  * `.drain` closes it after handling everything that has already arrived

  * `.flush` is kept when the server has received everything that was sent

  * `.rtt` is how long the server takes to answer

  * `.force-reconnect` goes to another connection

PUBLISH AND SUBSCRIBE
=====================

```raku
$nats.publish: "foo", "payload";
$nats.publish: "foo", $blob, :headers{ :Some<header> }, :reply-to<bar>;

whenever $nats.subscribe: "foo.*", :queue<workers> {
    say .subject, .header("Some"), .payload;   # also .data (Blob), .json and .headers
}

my $sub = $nats.subscribe: "foo.>", :10max-messages;
$sub.supply.tap: { ... };
$sub.unsubscribe;                              # or await $sub.drain
```

request
-------

```raku
say (await $nats.request: "ping", "hello", :2timeout).json;
$nats.request("who", :0max-messages, :1timeout).tap: { .payload.say };
```

A `Supply` with the answers, by default only one. With `:0max-messages` it gets everything that arrives before the timeout. It quits with `Nats::Error::NoResponders`, `Nats::Error::Timeout` or, if the answer is an error from a service, `Nats::Error::Service`.

On the other side, a message that expects an answer has `.reply`, `.reply-json` and `.reply-error`.

SUBSCRIPTIONS
=============

`Nats::Subscriptions` exports `subscriptions`, where the signature of each block says the subject. The types are checked and the message is in `message`. Its documentation has the details.

```raku
subscriptions {
    subscribe -> "orders", Int $id, "created" { ... }  # orders.*.created
    subscribe -> "logs", *@path               { ... }  # logs.>
    subscribe :queue<workers>, -> "jobs", $   { ... }

    # from a consumer of a stream, acked when the block ends
    subscribe :stream<orders>, :durable<worker>, :transaction, -> "orders", Int $id { ... }
}
```

SERVICES
========

A service answers requests, can be found by the other clients and has statistics.

```raku
service "calc", :version<1.0.0>, :description("Some math"), {
    endpoint -> "sum", Int $a, Int $b { $a + $b }    # sum.*.*
    endpoint "total", { .json.sum }                  # total
    group "v2", {
        endpoint -> "sum", *@numbers { @numbers.sum } # v2.sum.>
    }
}
```

What the block returns is the answer: a `Str` or a `Blob` as it is, and anything else as JSON. With a `Promise` it answers when it's kept and with a `Supply` it answers each value. If it dies, the one who asked gets a `Nats::Error::Service`; throw one to choose the `:code`. If an argument in the subject doesn't fit the block's signature, the one who asked gets a `Nats::Error::Service` with code 400 (NATS leaves the numbers up to the service; we borrow HTTP's "bad request"). If the block uses `message.reply`, what it returns is ignored.

The instances of a service share the requests. `:queue` changes the group and with `:!queue` all of them answer.

Without `Nats::Subscriptions` the same is as follows. The service is already started, with `:!start` it waits for a `.start`:

```raku
my $service = $nats.service: "calc", :version<1.0.0>;
$service.endpoint: -> "sum", Int $a, Int $b { $a + $b };
$service.group("v2").endpoint: "total", { .json.sum };

whenever $service.endpoint: "echo" { .reply: .payload }

say $service.stats;
await $service.stop;                                 # after answering what has already arrived
```

Using a service
---------------

For who uses it, a service is only a subject that answers, so it's a `.request` like any other, no matter in which language the service was written. The arguments of a route go in the subject, and the others in the payload:

```raku
use Nats;
use JSON::Fast;

my $nats = Nats.new;
await $nats.start;

say (await $nats.request: "sum.1.2", :2timeout).json;                     # 3
say (await $nats.request: "total", to-json([1, 2, 3]), :2timeout).json;   # 6
say (await $nats.request: "v2.sum.1.2.3", :2timeout).json;                # 6, from the group v2
```

The name of the service isn't part of the subject. Without a `:timeout` it waits for the answer forever.

It's a `Supply`, so it also works with `whenever`. If the endpoint answers many times, `:max-messages` says how many answers to wait for:

```raku
react {
    whenever $nats.request: "sum.1.2", :2timeout { say .json }
    whenever $nats.request: "countdown", :3max-messages, :2timeout { say .json }   # an endpoint that answers 3 times
}
```

When something goes wrong it throws, or quits if it's on a `whenever`:

```raku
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
```

`.services` finds the services that are running. It's a `Supply` with a hash for each instance that answers before the `:timeout`, 1 second by default:

```raku
say "{ .<name> } { .<version> } { .<id> }" for $nats.services.list;       # all of them

with await $nats.services("calc", :verb<INFO>).head {                     # the first one to answer
    say .<description>;
    say "{ .<name> }: { .<subject> }" for .<endpoints>.list;              # what it's possible to request
}

for $nats.services("calc", :verb<STATS>, :3timeout).list {
    say "{ .<id> }: { .<endpoints>.map(*.<num_requests>).sum } requests";
}
```

The `:verb` can be `PING` (the default), `INFO` or `STATS`, and with an id after the name only that instance answers. If there is none running it's empty.

JETSTREAM
=========

```raku
react whenever $nats.start {
    whenever $nats.stream("orders", "orders.>", :max-age(3600)).consumer: "worker", :ack-wait(60) {
        say .payload;
        .ack
    }
}
```

Listening to a stream, or to one of its consumers, creates what doesn't exist yet. The stream is only created if it has subjects, with just the name it has to exist already. If it exists with a different configuration it quits with a `Nats::Error::API`. To create it without listening, for example to publish, use `.create`.

The attributes of `Nats::Stream` and `Nats::Consumer` are the options from the server, in kebab-case. The ones inside of another option too, like `:consumer-limits{ :5max-ack-pending }`.

Publishing
----------

```raku
await $nats.publish: "orders.1", "...", :ack;        # quits if it wasn't stored
$nats.publish: "orders.1", "...", :ack, :msg-id<1>, :10expected-last-seq, :60ttl;

await $nats.transaction: {                           # everything or nothing
    .publish: "orders.1", "...";
    .publish: "orders.2", "...";
}
```

`transaction` needs a server 2.12 and a stream with `:allow-atomic`. `.publish-batch` does the same with a list.

For a lot of messages there is `.publish-fast`. They are stored while they are published, and it goes as fast as the stream can handle. It needs a server 2.14 and a stream with `:allow-batched`.

```raku
await $nats.publish-fast: -> $batch {                # waits for the server when it's too far behind
    $batch.publish: "metrics.$_", rand for ^100_000
}
await $nats.publish-fast: $supply.map: { "metrics.cpu" => $_ }
await $nats.publish-fast: @lines.map: { "logs" => $_ }
```

It emits a `Nats::FastBatch` when everything is stored. If a message gets lost or is refused the batch ends there and it quits with a `Nats::Error::Batch`, whose `.count` says how many were stored. With `:gaps-ok` it goes on, and they are on `.gaps` and `.errors`. The other options are `:flow` (at most how many messages for each ack: 100), `:outstanding` (how many acks can be missing, from 1 to 3: 2) and `:timeout` (5 seconds).

Nats::Stream
------------

  * `.create`, `.update`, `.delete`, `.info`, `.purge: :$filter, :$seq, :$keep`

  * `.msg: $seq`, `.msg: :last($subject)`, `.msg: :next($subject)`, `.msgs`, `.delete-msg: $seq`

  * `.supply`: the messages in order and without acks. If something gets lost it starts again from there

  * `.stored`: only the messages that are already there

  * `.consumer: $name`, `.consumers`, `.consumer-names`. Without a name the consumer is ephemeral

`$nats.streams`, `$nats.stream-names` and `$nats.account-info` are about the whole account.

Nats::Consumer
--------------

  * `.supply`: keeps asking for messages, or receives them if it has a `:deliver-subject`

  * `.fetch: 10, :5expires`, `.fetch: 10, :no-wait`, `.next`: only some messages

  * listening to a consumer creates it if it doesn't exist, `.create` is to create it before that. If it already exists it continues from where it was: with only the name it's used as it is, and with different options it quits with a `Nats::Error::API` instead of changing it. An explicit `.create` changes it

  * `.create`, `.update`, `.delete`, `.info`, `.pause: $seconds`, `.resume`, `.reset`, `.unpin`

Acks
----

```raku
whenever $consumer {
    .transaction: { save .json }
}
```

`.transaction` acks if the block ends well and naks if it dies, after `:delay` seconds. While it runs, it asks for more time every `:keep-alive` seconds. The exception goes on.

By hand: `.ack`, `await .ack: :sync`, `.ack-next`, `.nak: :5delay`, `.in-progress`, `.term: "reason"` and `.metadata`.

KEY-VALUE
=========

```raku
my %kv := await $nats.kv("config", :5history).create;

%kv<color> = "red";
say %kv<color>;
%kv<color>:delete;
.say for %kv;

whenever %kv { say "{ .key } is now { .value }" }    # the current values and every change
```

The variable can also be the bucket. The connection comes from `:nats` or from `$*NATS`, on the first use:

```raku
my $*NATS = $nats;

my %kv is Nats::KV["config", :5history];
await %kv.create;                                    # only if it can be missing

my %other := Nats::KV[$name, :$nats].new;            # when the name is on a variable
```

After an `is`, Raku reads what is between the brackets while it compiles. So the name has to be already known there, and `:$nats` only works with a variable of the main program, on recent Rakudos. Everywhere else use `$*NATS` or `:=`.

The name and the connection are part of the type, that's also the one of what `.kv` returns:

```raku
$nats.kv("config") ~~ Nats::KV["config", :$nats];    # True
$nats.kv("config") ~~ $other-nats.kv("config");      # False
$nats.kv("config") ~~ Nats::KV["config"];            # is it from $*NATS? Without a $*NATS any connection is ok

sub setup($kv where Nats::KV["config"]) { ... }
```

A bucket keeps the connection that `$*NATS` had when it was created, even if `$*NATS` changes later. Recent Rakudos create the variable of an `is` when they enter its block, so if `$*NATS` is only set after that, as on the main program, it's the one of the first use.

The subscripts accept the options of `.get`, `.put` and `.delete`:

```raku
say %kv<color>:3revision;                            # the value of the revision 3
%kv<color>:new = "blue";                             # only if it doesn't exist
%kv<color>:3revision = "green";                      # only if the revision 3 is still the last one
%kv<color>:60ttl = "yellow";                         # expires after 60 seconds
%kv<color>:delete:purge;                             # its history too
```

The `:ttl` needs a bucket with `:limit-marker-ttl` and, if it has a `:history`, that's also the minimum.

  * `.get: $key, :$revision` gives an entry, with `.value`, `.data`, `.json`, `.revision` and `.created`

  * `.put: $key, $value` gives the revision. `:new` only creates, `:revision` only if nobody has changed it and `:ttl` makes it expire

  * `.delete`, `.purge`, `.purge-deletes`, `.keys: "a.*"`, `.entries: $key` (its history)

  * `.supply: "a.*", :history, :updates-only, :ignore-deletes, :meta-only`

  * `.create`, `.update`, `.destroy`, `.info`

OBJECT STORE
============

```raku
my %files := await $nats.object-store("files").create;

%files.put: "photo.jpg".IO;
%files.put: "notes", "some text", :description<bla>;
say %files.slurp: "notes";
%files.download: "photo.jpg", "/tmp/photo.jpg";
%files.get("photo.jpg").tap: { ... };                # one chunk at a time
```

  * `%files<name>` is a `Blob` with the content, and `%files<name>:!bin` a `Str`. Assigning accepts the options of `.put`: `%files<name>:description<bla> = "..." `

  * `.info: $name`, `.list`, `.update-info`, `.link`, `.delete`, `.supply` (the changes)

  * `.create`, `.update`, `.seal`, `.destroy`

  * `my %files is Nats::ObjectStore["files"]` gives the store, like `Nats::KV`

AUTHOR
======

Fernando Corrêa de Oliveira <fco@cpan.org>

LICENSE
=======

Artistic License 2.0.

