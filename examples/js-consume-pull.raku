#!/usr/bin/env raku

use lib "lib";

use Nats;

given Nats.new -> $nats {
    react whenever $nats.start {
        whenever $nats.stream("TEST", "js.test").create {
            whenever .consumer("dur", :filter-subject<js.test>).create {
                whenever .fetch: 15, :no-wait {
                    say "{ .metadata<stream-seq> }: { .payload }";
                    .ack
                }
            }
        }
    }
    $nats.stop
}
