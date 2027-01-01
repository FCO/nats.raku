#!/usr/bin/env raku

use lib "lib";

use Nats::Client;
use Nats::Subscriptions;

# Needs a stream with orders.>, for example:
#   await $nats.stream("orders", "orders.>").create
my $subscriptions = subscriptions {
    subscribe :stream<orders>, :durable<printer>, :transaction, -> "orders", Int $id {
        say "order $id: ", message.payload;
    }
    subscribe :stream<orders>, :durable<auditor>, -> "orders", Int $id {
        say "auditing $id";
        message.ack
    }
}

my $client = Nats::Client.new: :$subscriptions;

$client.start;

react whenever signal(SIGINT) { $client.stop; exit }
