#!/usr/bin/env raku

use lib "lib";

use Nats;

given Nats.new {
    react whenever .start {
        whenever Supply.interval: 1 -> $i {
            whenever .request: "bla.ble_{ $i }.bli", "testing\n\trequest:\n\t\t$i", :5timeout {
                say "got response:\n{ .payload.indent: 4 }";
            }
        }
    }
}
