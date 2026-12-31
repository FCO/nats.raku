#!/usr/bin/env raku

use lib "lib";

use Nats;

given Nats.new {
    react whenever .start {
        whenever .stream("test", |<bla.ble.* bli.blo.*>).create {
            whenever .consumer("test").create {
                whenever .supply {
                    .transaction: { say "{ .subject }: { .payload }" }
                }
            }
        }
    }
}
