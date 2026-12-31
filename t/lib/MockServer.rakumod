unit module MockServer;

# What is mocked. Not every Raku can mock IO::Socket::Async itself
class MockSocket is export {
    method connect($host, $port)  { Nil }
    method print($data)           { Nil }
    method write($data)           { Nil }
    method Supply(:$bin)          { Nil }
    method close                  { Nil }
}

# What a mocked socket receives: the handshake of the server and then what the test emits
sub server-supply(Supplier $supplier) is export {
    supply {
        whenever $supplier.Supply { .emit }
        emit "INFO \{}\r\nPONG\r\n";
    }
}
