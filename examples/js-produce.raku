#!/usr/bin/env raku

use lib "lib";

use Nats;

given Nats.new -> $nats {
    react whenever $nats.start {
        whenever $nats.stream("TEST", "js.test").create {
            for 1 .. 15 {
                whenever $nats.publish: "js.test", "msg $_", :ack {
                    say "stored: { .json<seq> }"
                }
            }
        }
    }
    $nats.stop
}
