class Nats::Error is Exception {
    has Str $.message;
    method message { $!message }
}

class Nats::Error::Timeout      is Nats::Error {}
class Nats::Error::NoResponders is Nats::Error {}
class Nats::Error::Closed       is Nats::Error {}

# An error status or a JetStream API error
class Nats::Error::API is Nats::Error {
    has $.code;
    has $.err-code;
}
