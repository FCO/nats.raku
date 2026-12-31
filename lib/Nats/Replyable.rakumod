use JSON::Fast;
unit role Nats::Replyable;

has Str  $.reply-to;
has Bool $!replied = False;

method replied { $!replied }

method reply($payload = "", |c) {
    $!replied = True;
    $.nats.publish: $!reply-to, $payload, |c
}

method reply-json(\json, |c) { $.reply: to-json(json, :!pretty), |c }

# The request quits with a Nats::Error::Service
method reply-error(Str $message, UInt :$code = 500, :$payload = "", :%headers is copy, |c) {
    %headers<Nats-Service-Error>      = $message.lines.join: " ";
    %headers<Nats-Service-Error-Code> = $code;
    $.reply: $payload, :%headers, |c
}
