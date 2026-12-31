use JSON::Fast;
use Nats::Error;
use Nats::Workarounds;
use Nats::Message;
use Nats::Crypto;

# Constantes principais
constant JS = '$JS';
constant JS-API = JS ~ '.API';

# Stream Subjects
constant STREAM-CREATE     = JS-API ~ '.STREAM.CREATE.%s';
constant STREAM-UPDATE     = JS-API ~ '.STREAM.UPDATE.%s';
constant STREAM-INFO       = JS-API ~ '.STREAM.INFO.%s';
constant STREAM-DELETE     = JS-API ~ '.STREAM.DELETE.%s';
constant STREAM-PURGE      = JS-API ~ '.STREAM.PURGE.%s';
constant STREAM-MSG-GET    = JS-API ~ '.STREAM.MSG.GET.%s';
constant STREAM-MSG-DELETE = JS-API ~ '.STREAM.MSG.DELETE.%s';
constant DIRECT-GET        = JS-API ~ '.DIRECT.GET.%s';

# Consumer Subjects
constant CONSUMER-CREATE   = JS-API ~ '.CONSUMER.CREATE.%s.%s';
constant CONSUMER-INFO     = JS-API ~ '.CONSUMER.INFO.%s.%s';
constant CONSUMER-DELETE   = JS-API ~ '.CONSUMER.DELETE.%s.%s';
constant CONSUMER-LIST     = JS-API ~ '.CONSUMER.LIST.%s';
constant CONSUMER-NAMES    = JS-API ~ '.CONSUMER.NAMES.%s';
constant CONSUMER-MSG-NEXT = JS-API ~ '.CONSUMER.MSG.NEXT.%s.%s';
constant CONSUMER-PAUSE    = JS-API ~ '.CONSUMER.PAUSE.%s.%s';
constant CONSUMER-RESET    = JS-API ~ '.CONSUMER.RESET.%s.%s';
constant CONSUMER-UNPIN    = JS-API ~ '.CONSUMER.UNPIN.%s.%s';

constant ALREADY-EXISTS = 10148;

# JetStream uses nanoseconds, here everything is in seconds
constant NANOS     = 1_000_000_000;
constant DURATIONS = set <max-age duplicate-window subject-delete-marker-ttl ack-wait inactive-threshold
    max-expires idle-heartbeat priority-timeout backoff expires>;

# What is defined, from kebab-case and seconds to snake_case and nanoseconds
sub to-api(*%options --> Map()) is export {
    %options.map: {
        next if !.value.defined || .value ~~ Bool | Positional | Associative && !.value;
        .key.trans("-" => "_") => do given .value -> $value {
            when .key ∈ DURATIONS   { $value ~~ Positional ?? $value.map({ ($_ * NANOS).Int }).Array !! ($value * NANOS).Int }
            when $value ~~ DateTime { $value.utc.Str }
            default                 { $value }
        }
    }
}

sub from-api(%options --> Map()) is export {
    %options.map: {
        my $key = .key.trans: "_" => "-";
        $key => $key ∈ DURATIONS ?? .value ~~ Positional ?? (.value.map: */NANOS).Array !! .value / NANOS !! .value
    }
}

# The attributes of an object, without the ones that aren't configuration
sub to-map($obj --> Map()) {
    my %options = $obj.^attributes(:local)
        .grep({ .name.substr(2) ∉ <nats stream durable exists ready parent creates> })
        .map: { .name.substr(2) => .get_value: $obj };
    to-api |%options
}

# All the items of a list that comes in pages
sub paged($nats, Str $subject, Str $key, *%options --> Supply) is export {
    supply {
        my $offset = 0;
        sub page {
            whenever $nats.request: $subject, to-json to-api |%options, :$offset {
                my %page  = .json;
                my @items = |(%page{$key} // ());
                .emit for @items;
                $offset += @items;
                # WORKAROUND(mutsu): `?? !!` would do, but there only a `done` that is a statement ends an await
                # https://github.com/tokuhirom/mutsu/issues/25913
                if @items && $offset < %page<total> { page } else { done }
            }
        }
        page
    }
}

class Nats::Consumer {...}

# A consumer from what the server knows about it
sub existing($nats, Str $stream, % (Str :$name, :%config, *%)) {
    Nats::Consumer.new: :$nats, :$stream, :durable(%config<durable_name>.defined), |from-api(%config), :$name, :exists
}

# See https://docs.nats.io/nats-concepts/jetstream/streams for the options
class Nats::Stream {
    has $.nats is required;
    has Str()  $.name is required;
    has Str()  @.subjects;
    has Str()  $.description;
    has Str()  $.retention                 = 'limits';
    has Str()  $.storage                   = 'file';
    has Str()  $.discard                   = 'old';
    has Str()  $.compression;
    has Str()  $.persist-mode;
    has Int()  $.max-msgs;
    has Int()  $.max-bytes;
    has Real() $.max-age;
    has Int()  $.max-msg-size;
    has Int()  $.max-msgs-per-subject;
    has Int()  $.max-consumers;
    has Int()  $.num-replicas;
    has Real() $.duplicate-window;
    has Real() $.subject-delete-marker-ttl;
    has UInt() $.first-seq;
    has Bool() $.no-ack                    = False;
    has Bool() $.sealed                    = False;
    has Bool() $.deny-delete               = False;
    has Bool() $.deny-purge                = False;
    has Bool() $.discard-new-per-subject   = False;
    has Bool() $.mirror-direct             = False;
    has Bool() $.allow-direct              = False;
    has Bool() $.allow-rollup-hdrs         = False;
    has Bool() $.allow-msg-ttl             = False;
    has Bool() $.allow-msg-counter         = False;
    has Bool() $.allow-msg-schedules       = False;
    has Bool() $.allow-atomic              = False;
    has Bool() $.allow-batched             = False;
    has        %.mirror;
    has        @.sources;
    has        %.metadata;
    has        %.placement;
    has        %.republish;
    has        %.subject-transform;
    has        %.consumer-limits;
    # If listening to it creates it. Only with a name it would be easy to create a wrong one
    has Bool    $.creates                  = ?(@!subjects || %!mirror || @!sources);
    has Promise $!ready;

    trusts Nats::Consumer;

    method !request(Str $template, *%options) {
        my %payload := to-api |%options;
        $!nats.request: $template.sprintf($!name), |(to-json %payload if %payload)
    }

    # Emit the stream when it's done. Listening to the stream, or to one of its consumers, already creates it
    method create { emit-when $!ready = self!done: STREAM-CREATE }
    method update { emit-when $!ready = self!done: STREAM-UPDATE }
    method delete {
        $!ready = Nil;
        self!request: STREAM-DELETE
    }

    method !done(Str $template --> Promise) { self!request($template, |self.&to-map).map({ self }).Promise }

    # What has to be waited for before using it, if there is something
    method !ready(--> Promise) {
        return Promise unless $!creates;
        return $!ready.status == Kept ?? Promise !! $!ready if $!ready.defined && $!ready.status != Broken;
        $!ready = self!done: STREAM-CREATE
    }

    method info(Str :$subjects-filter, Bool :$deleted-details, UInt :$offset) {
        self!request: STREAM-INFO, :$subjects-filter, :$deleted-details, :$offset
    }

    # Everything, or only what is in :filter, before :seq or all but the last :keep
    method purge(Str :$filter, UInt :$seq, UInt :$keep) { self!request: STREAM-PURGE, :$filter, :$seq, :$keep }

    # A stored message: by its sequence, the :last one of a subject or the :next
    # one of a subject, starting :from a sequence
    multi method msg(UInt $seq)                    { self!msg: :$seq }
    multi method msg(Str :$last!)                  { self!msg: :last-by-subj($last) }
    multi method msg(Str :$next!, UInt :$from = 1) { self!msg: :next-by-subj($next), :seq($from) }

    method !msg(*%options) {
        return self!request: DIRECT-GET, |%options if $!allow-direct;
        self!request(STREAM-MSG-GET, |%options).map: {
            given .json<message> {
                my $headers = decode-base64 .<hdrs> // "";
                my $msg = Nats::Message.new:
                    :subject(.<subject>), :$!nats, :hsize($headers.bytes),
                    :data($headers ~ decode-base64 .<data> // "");
                # The same ones that come from a direct get
                $msg.headers<Nats-Stream Nats-Subject Nats-Sequence Nats-Time-Stamp> =
                    ($!name, .<subject>, .<seq>, .<time>).map: { [.Str] }
                $msg
            }
        }
    }

    # Many messages at once, needs :allow-direct: the last one of each
    # subject, or a :batch of messages :from a sequence
    method msgs(*@multi-last, UInt :$batch, UInt :$from, Str :$subject, UInt :$up-to-seq, Real :$timeout = 5) {
        my $payload = to-json to-api
            :@multi-last, :$batch, :next-by-subj($subject), :$up-to-seq, :seq(@multi-last ?? $from !! $from // 1);
        my $msgs = $!nats.request: DIRECT-GET.sprintf($!name), $payload, :0max-messages, :$timeout;
        supply {
            whenever $msgs {
                # The batch ends with an empty message
                done if .status;
                .emit
            }
        }
    }

    # With :erase the content is overwritten
    method delete-msg(UInt $seq, Bool :$erase = False) {
        self!request: STREAM-MSG-DELETE, :$seq, |(:no-erase unless $erase)
    }

    # Without a name it's an ephemeral one
    multi method consumer(Str $name, |c) { Nats::Consumer.new: |c, :$!nats, :$name, :stream($!name), :parent(self) }
    multi method consumer(*%config)      { self.consumer: $!nats.unique-id, :!durable, |%config }

    method consumers {
        paged($!nats, CONSUMER-LIST.sprintf($!name), "consumers").map: { existing $!nats, $!name, $_ }
    }

    method consumer-names { paged $!nats, CONSUMER-NAMES.sprintf($!name), "consumers" }

    # What is stored right now, in order. Accepts the options of a consumer
    method stored(UInt :$batch = 100, *%config --> Supply) {
        supply {
            my $consumer = self.consumer: :ack-policy<none>, :mem-storage, :1num-replicas, :60inactive-threshold, |%config;
            my $left;

            sub more {
                my $before = $left;
                whenever $consumer.fetch: $left min $batch, :30expires {
                    $left--;
                    .emit;
                    LAST {
                        die Nats::Error::Timeout.new: :message("The messages stopped arriving") if $left == $before;
                        # WORKAROUND(mutsu): `?? !!` would do, but there only a `done` that is a statement ends an await
                        # https://github.com/tokuhirom/mutsu/issues/25913
                        if $left { more } else { done }
                    }
                }
            }

            # On older Rakudos an await inside of a supply can wait forever
            whenever $consumer.create {
                whenever $consumer.info {
                    $left = .json<num_pending>;
                    if $left { more } else { done }
                }
            }
            CLOSE { start { try await $consumer.delete } }
        }
    }

    # All the messages in order, without acks. If something goes wrong (lost messages,
    # reconnection...) it continues from where it was. Accepts the options of a consumer
    method supply(Real :$idle-heartbeat = 5, UInt :$opt-start-seq is copy, *%config --> Supply) {
        supply {
            my ($consumer, $created, $last-seen, $consumer-seq);

            # It can still be being created
            sub remove($created) { start { try await (await $created).delete } }

            sub restart {
                remove $_ with $created;
                my $new  = $consumer = self.consumer:
                    |%config,
                    |%(|(:deliver-policy<by_start_sequence>, :$opt-start-seq with $opt-start-seq)),
                    :deliver-subject($!nats.inbox), :ack-policy<none>, :1max-deliver, :1num-replicas,
                    :mem-storage, :flow-control, :$idle-heartbeat, :inactive-threshold($idle-heartbeat * 10);
                $last-seen    = now;
                $consumer-seq = 0;

                whenever $created = $new.create.Promise { }
                whenever $new.supply: :heartbeats {
                    next unless $new === $consumer;
                    $last-seen = now;
                    next if .status;
                    my %meta := .metadata;
                    if %meta<consumer-seq> == ++$consumer-seq {
                        $opt-start-seq = %meta<stream-seq> + 1;
                        .emit
                    } else { restart }
                }
            }

            restart;
            whenever Supply.interval: $idle-heartbeat, $idle-heartbeat {
                restart if now - $last-seen > $idle-heartbeat * 2
            }
            CLOSE remove $created
        }
    }

    method Supply { $.supply }
}

# See https://docs.nats.io/nats-concepts/jetstream/consumers for the options
class Nats::Consumer {
    has $.nats is required;
    has Str $.name is required;
    has Str $.stream is required;
    has Bool()   $.durable         = True;
    has Str()    $.description;
    has Str()    $.deliver-policy  = 'all';
    has Str()    $.ack-policy      = 'explicit';
    has Str()    $.replay-policy   = 'instant';
    has Str()    $.filter-subject;
    has Str()    @.filter-subjects;
    has Str()    $.deliver-subject;
    has Str()    $.deliver-group;
    has Str()    $.sample-freq;
    has UInt()   $.opt-start-seq;
    has          $.opt-start-time;
    has          $.pause-until;
    has Real()   $.ack-wait;
    has Real()   @.backoff;
    has Int()    $.max-deliver;
    has Int()    $.max-ack-pending;
    has Int()    $.max-waiting;
    has Int()    $.max-batch;
    has Int()    $.max-bytes;
    has Real()   $.max-expires;
    has Int()    $.num-replicas;
    has Int()    $.rate-limit-bps;
    has Real()   $.inactive-threshold;
    has Real()   $.idle-heartbeat;
    has Bool()   $.flow-control    = False;
    has Bool()   $.headers-only    = False;
    has Bool()   $.mem-storage     = False;
    has          %.metadata;
    has Str()    @.priority-groups;
    has Str()    $.priority-policy;
    has Real()   $.priority-timeout;
    has          $!parent is built;
    has Bool     $!exists is built = False;
    has Promise  $!ready;

    method config(--> Map()) { |self.&to-map, |(:durable_name($!name) if $!durable) }

    method !request(Str $template, *%options) {
        my %payload := to-api |%options;
        $!nats.request: $template.sprintf($!stream, $!name), |(to-json %payload if %payload)
    }

    # Emit the consumer when it's done. Listening to a consumer already creates it, .create is only
    # needed to do it before that
    method create { emit-when $!ready = self!create }
    method update { emit-when $!ready = self!create: :action<update> }
    method info   { self!request: CONSUMER-INFO }
    method delete {
        $!exists = False;
        $!ready  = Nil;
        self!request: CONSUMER-DELETE
    }

    method !create(*%action --> Promise) {
        my &create = { self!request(CONSUMER-CREATE, :stream-name($!stream), :$.config, |%action).map({ self }).Promise }
        with $!parent && $!parent!Nats::Stream::ready -> $stream {
            return start { await $stream; await create }
        }
        create
    }

    # The consumer to listen to, it only asks the server for the first time. It never changes one that
    # already exists: it has to be the same or, if this one only has a name, it's used as it is
    method !ready(--> Promise) {
        return Promise.kept: self if $!exists;
        return $!ready            if $!ready.defined && $!ready.status !~~ Broken;
        $!ready = self!create(:action<create>).then: {
            when .status == Kept { self }
            .cause.rethrow unless (.cause.?err-code // 0) == ALREADY-EXISTS && self!only-named;
            existing $!nats, $!stream, (await $.info).json
        }
    }

    method !only-named { $.config eqv Nats::Consumer.new(:$!nats, :$!stream, :$!name, :$!durable).config }

    method !listen(&messages --> Supply) {
        supply {
            whenever self!ready -> $consumer {
                whenever messages $consumer {
                    .emit;
                    LAST done
                }
            }
        }
    }

    # Until a DateTime or for some seconds
    multi method pause(DateTime $pause-until) { self!request: CONSUMER-PAUSE, :$pause-until }
    multi method pause(Real $seconds)         { self.pause: DateTime.now.later: :$seconds }
    method resume                             { self!request: CONSUMER-PAUSE }

    # Delivers again from the last ack or from a sequence
    method reset(UInt $seq?) { self!request: CONSUMER-RESET, :$seq }

    method unpin(Str $group) { self!request: CONSUMER-UNPIN, :$group }

    # The messages, for as long as someone is listening. If it's a pull consumer :batch is how
    # many messages it asks for each time, and it also accepts the options of a pull request:
    # :max-bytes, :group, :priority, :min-pending and :min-ack-pending
    method supply(UInt :$batch = 100, Real :$expires = 30, Real :$idle-heartbeat = $expires / 3, |c --> Supply) {
        self!listen: {
            .deliver-subject ?? $_!push: |c !! $_!pull: :$batch, :$expires, :$idle-heartbeat, :continuous, |c
        }
    }

    method Supply { $.supply }

    # At most $batch messages. Ends before that if there is nothing new after :expires
    # seconds or, with :no-wait, as soon as there are no more messages
    method fetch(UInt $batch = 1, Real :$expires = 5, Bool :$no-wait = False, |c --> Supply) {
        self!listen: { $_!pull: :$batch, |($no-wait ?? :$no-wait !! :$expires), |c }
    }

    method next(|c --> Supply) { self.fetch: |c }

    method !pull(Bool :$continuous = False, UInt :$batch, Real :$expires, Real :$idle-heartbeat, *%options) {
        supply {
            my $sub = $!nats.subscribe: $!nats.inbox;
            my ($received, $last-seen, $id);

            sub ask {
                $received  = 0;
                $last-seen = now;
                $!nats.publish:
                    CONSUMER-MSG-NEXT.sprintf($!stream, $!name),
                    to-json(to-api :$batch, :$expires, :$idle-heartbeat, :$id, |%options),
                    :reply-to($sub.subject)
            }

            whenever $sub.supply -> $msg {
                $last-seen = now;
                my $over   = False;
                given $msg.status {
                    when !*.defined {
                        $id = $_ with $msg.header: "Nats-Pin-Id";
                        emit $msg;
                        $over = ++$received == $batch;
                    }
                    when 100       { }
                    when 404 | 408 { $over = True }
                    when 423       { $id = Nil; $over = True }
                    when 409 && $msg.description.contains: / :i exceed | completed | leadership / { $over = True }
                    default        { die $msg.error }
                }
                # WORKAROUND(mutsu): `?? !!` would do, but there only a `done` that is a statement ends an await
                # https://github.com/tokuhirom/mutsu/issues/25913
                if $over && $continuous { ask }
                elsif $over             { done }
                LAST done;
            }
            ask;
            if $continuous {
                # Nobody has heard about the last pull, probably because of a reconnection
                whenever Supply.interval: $idle-heartbeat, $idle-heartbeat {
                    ask if now - $last-seen > $idle-heartbeat * 2
                }
            } elsif $expires {
                whenever Promise.in: $expires + 1 { done }
            }
            CLOSE $sub.unsubscribe;
        }
    }

    method !push(Bool :$heartbeats = False) {
        my $sub = $!nats.subscribe: $!deliver-subject, |(:queue($_) with $!deliver-group);
        my $messages = $sub.supply;
        supply {
            whenever $messages {
                if .status {
                    # Flow control: tells the server that it can send more
                    .reply if .?reply-to;
                    $!nats.publish: $_ with .header: "Nats-Consumer-Stalled";
                }
                .emit if $heartbeats || !.status;
                LAST done;
            }
            CLOSE $sub.unsubscribe;
        }
    }
}
