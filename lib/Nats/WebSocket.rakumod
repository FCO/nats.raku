use Nats::Crypto;
unit class Nats::WebSocket;

# The minimum of the WebSocket protocol needed to talk to a NATS server,
# with the same interface as the socket that it wraps.

has          $!socket is built is required;
has Supplier $!in     .= new;
has Buf      $!buffer .= new;
has Promise  $!ready  .= new;

enum Opcode (:Continuation(0), :Binary(2), :Close(8), :Ping(9), :Pong(10));

method connect($socket, Str :$host! --> Promise) {
    self.new(:$socket)!handshake: $host
}

method !handshake(Str $host) {
    $!socket.Supply(:bin).tap:
        { $!buffer.append: $_; $!ready ?? self!read-frames !! self!read-response },
        done => { try $!ready.break: "WebSocket connection closed on the handshake"; $!in.done },
        quit => { try $!ready.break: $_; $!in.quit: $_ };
    $!socket.print: (
        "GET / HTTP/1.1",
        "Host: $host",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Key: { base64url(random-bytes 16).trans: "-_" => "+/" }",
        "Sec-WebSocket-Version: 13",
    ).join("\r\n") ~ "\r\n\r\n";
    $!ready
}

sub random-bytes($n) { buf8.new: (^256).roll: $n }

method !read-response {
    my $end = $!buffer.decode("latin-1").encode("latin-1").list.rotor(4 => -3).first: * eqv (13, 10, 13, 10), :k;
    return without $end;
    my $status = $!buffer.subbuf(0, $end).decode("latin-1").lines.head;
    $!buffer .= subbuf: $end + 4;
    return $!ready.break: "WebSocket refused: $status" unless $status.contains: " 101 ";
    # What has already arrived is delivered as soon as someone taps the supply
    $!ready.keep: self;
}

method !read-frames {
    while $!buffer.elems >= 2 {
        my $opcode = $!buffer[0] +& 0x0F;
        my $size   = $!buffer[1] +& 0x7F;
        my $start  = 2;
        given $size {
            when 126 { return if $!buffer.elems < 4;  $size = $!buffer.read-uint16: 2, BigEndian; $start = 4  }
            when 127 { return if $!buffer.elems < 10; $size = $!buffer.read-uint64: 2, BigEndian; $start = 10 }
        }
        return if $!buffer.elems < $start + $size;
        my $data = $!buffer.subbuf: $start, $size;
        $!buffer .= subbuf: $start + $size;
        given $opcode {
            when Binary | Continuation { $!in.emit: $data   }
            when Ping                  { self!send: Pong, $data }
            when Close                 { self.close         }
        }
    }
}

# Frames sent by a client are always masked
method !send(Opcode $opcode, Blob $data) {
    my $frame = buf8.new: 0x80 +| $opcode;
    given $data.bytes {
        when * < 126    { $frame.append: 0x80 +| $_ }
        when * < 65_536 { $frame.append: 0x80 +| 126; $frame.write-uint16: 2, $_, BigEndian }
        default         { $frame.append: 0x80 +| 127; $frame.write-uint64: 2, $_, BigEndian }
    }
    my $mask = random-bytes 4;
    $!socket.write: $frame ~ $mask ~ ($data ~^ blob8.new: |$mask xx $data.bytes div 4 + 1).subbuf: 0, $data.bytes
}

method Supply(:$bin) {
    supply {
        whenever $!in.Supply { .emit }
        self!read-frames;
    }
}

method write(Blob $data)  { self!send: Binary, $data }
method print(Str() $data) { self.write: $data.encode }

method close { $!socket.close }
