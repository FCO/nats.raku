use JSON::Fast;
unit role Nats::Replyable;

has Str  $.reply-to;

method reply($payload = "", |c) {
    $.nats.publish: $!reply-to, $payload, |c
}

method reply-json(\json, |c) {
    $.nats.publish: $!reply-to, to-json(json), |c
}
