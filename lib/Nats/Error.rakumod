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

# A fast batch that ended before its last message. The first .count messages of the .batch were stored
class Nats::Error::Batch is Nats::Error {
    has $.batch handles <count>;
    has $.cause;
    method message { "Only the first $.count messages of the batch were stored: { $!cause.?message // "some were lost" }" }
}

# What a service answers when it couldn't handle the request
class Nats::Error::Service is Nats::Error {
    has UInt() $.code = 500;
}
