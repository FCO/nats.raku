use JSON::Fast;
use Nats::Error;
use Nats::Replyable;
use Nats::JetStream::Ackable;
unit class Nats::Message;

has Str  $.subject;
has UInt $.sid;
has Str  $.payload;
has Blob $.data;
has      %.headers;
has UInt $.status;
has Str  $.description;
has      $.nats where { .^can('publish') }

submethod TWEAK(:$reply-to, UInt :$hsize) {
    with $reply-to {
        self does Nats::Replyable($_)      if self !~~ Nats::Replyable;
        self does Nats::JetStream::Ackable if .starts-with: '$JS.ACK.';
    }
    if $hsize {
        # As on HTTP, what isn't UTF-8 is latin-1
        self!parse-headers: .&{ (try .decode) // .decode: 'latin-1' } given $!data.subbuf: 0, $hsize;
        $!data .= subbuf: $hsize;
    } elsif $!payload.defined && $!payload.starts-with: 'NATS/1.0' {
        my ($head, $body) = $!payload.split: /\n\n/, 2;
        self!parse-headers: $head;
        $!payload = $_ with $body;
    }
}

method !parse-headers(Str $_) {
    my ($first, @lines) = .lines;
    if $first ~~ /^ 'NATS/1.0' \h+ $<status>=[\d+] \h* $<description>=[\N*]/ {
        $!status      = +$<status>;
        $!description = ~$<description>;
    }
    for @lines.grep: *.contains: ':' {
        my ($key, $value) = .split: ':', 2;
        %!headers{$key.trim}.push: $value.trim;
    }
}

# Bytes that aren't valid UTF-8 don't get lost, but .data is the way to read a binary payload
method payload { $!payload //= (try $!data.decode) // $!data.decode: 'utf8-c8' }
method data    { $!data    //= $!payload.encode }

method header(Str $name) { .head with %!headers{$name} }

method json() { from-json $.payload }

# The error, if that's what this message is: a status or an answer from the JetStream API
method error {
    return Nats::Error::NoResponders.new: :message("There is nobody to answer") if $!status && $!status == 503;
    return Nats::Error::API.new: :code($!status), :message($!description)       if $!status && $!status >= 400;
    return Nats::Error::Service.new: :code($_), :message($.header("Nats-Service-Error") // "")
        with $.header: "Nats-Service-Error-Code";
    # An answer from the API has neither of them, so the "error" is from what someone has stored
    return if %!headers || self.?reply-to || !$.payload.contains: '"error"';
    given try $.json {
        when Associative {
            given .<error> {
                when Associative {
                    Nats::Error::API.new: :message(.<description>), :code(.<code>), |(:err-code($_) with .<err_code>)
                }
            }
        }
    }
}
