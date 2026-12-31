unit module MockServer;

# What a mocked socket receives: the handshake of the server and then what the test emits
sub server-supply(Supplier $supplier) is export {
    supply {
        whenever $supplier.Supply { .emit }
        emit "INFO \{}\r\nPONG\r\n";
    }
}
