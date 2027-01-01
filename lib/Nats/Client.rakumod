use Nats;
unit class Nats::Client;

has       $.nats-class    = Nats;
has Str() @.servers       = Nats.default-url;
has Nats  $.nats          = $!nats-class.new: :@!servers;
has       $.subscriptions is required;

method start {
    await $!nats.start;

    # A service only is ready when its promise is kept
    await $!subscriptions.subscriptions.map({ .($!nats) }).grep: Promise
}

method stop {
    $!nats.stop;
}
