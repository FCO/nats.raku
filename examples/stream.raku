#!/usr/bin/env raku

use lib "lib";

use Nats;

given Nats.new {
    react whenever .start {
        whenever .stream("test", |<bla.ble.* bli.blo.*>).consumer: "test" {
            .transaction: { say "{ .subject }: { .payload }" }
        }
    }
}
