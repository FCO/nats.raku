#!/usr/bin/env raku

use lib "lib";

use Nats;
use Nats::Client;
use Nats::Subscriptions;

my $nats = Nats.new;

my $subscriptions = subscriptions {
    my Int %counter;
    subscribe -> "counter", Str $name, "increment" {
        say "$name: ", %counter{$name}++
    }
    subscribe -> "counter", Str $name, "sub" {
        say "$name: ", %counter{$name} -= message.payload.Int
    }
    subscribe -> "counter", Str $name, "add" {
        say "$name: ", %counter{$name} += message.payload.Int
    }
    subscribe -> "counter", Str $name {
        message.reply: %counter{$name}
    }
    subscribe -> "counter" {
        message.reply-json: %counter
    }
}

my $client = Nats::Client.new: :$nats, :$subscriptions;

$client.start;

react {
    whenever signal(SIGINT) { $client.stop; exit }
    whenever Supply.interval: 1 -> $count {
        whenever $nats.request: "bla.ble{ $count }.bli", "testing... { $count }", :1timeout {
            say "response: { .payload.subst: /\n+/, ' ' }";
            $nats.publish: "counter.my_request.increment"
        }
    }
}
