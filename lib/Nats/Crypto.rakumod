use NativeCall;
unit module Nats::Crypto;

# The little that NATS needs from OpenSSL: ed25519 for NKeys, SHA-256 for the object store and
# client certificates. It's only loaded when one of those is used.

# macOS aborts the process when its own libcrypto, the one without a version, is loaded.
# There it has to be the one of Homebrew or MacPorts, that aren't on the path of the libraries
my constant MACOS = «/opt/homebrew/opt/openssl@3/lib /usr/local/opt/openssl@3/lib /opt/homebrew/lib /usr/local/lib /opt/local/lib»;

sub candidates(Str $name, Bool :$macos = $*KERNEL.name eq "darwin") {
    my @names = $name, |(MACOS.map: { "$_/$name" } if $macos);
    (v3, v1.1, v4, |(Version unless $macos)).map: -> $version {
        |@names.map: { $*VM.platform-library-name(.IO, |(:$version if $version.defined)).Str }
    }
}

sub openssl(Str $name, Str $symbol) {
    candidates($name).first({ try { cglobal($_, $symbol, Pointer); True } })
        // die "Nats: could not find OpenSSL's lib$name"
}

sub libcrypto { state $ = openssl "crypto", "EVP_sha256" }
sub libssl    { state $ = openssl "ssl", "SSL_new" }

constant ED25519 = 1087;

sub EVP_PKEY_new_raw_private_key(int32, Pointer, Blob, size_t --> Pointer)       is native(&libcrypto) {*}
sub EVP_PKEY_get_raw_public_key(Pointer, Buf, size_t is rw --> int32)            is native(&libcrypto) {*}
sub EVP_PKEY_free(Pointer)                                                       is native(&libcrypto) {*}
sub EVP_MD_CTX_new(--> Pointer)                                                  is native(&libcrypto) {*}
sub EVP_MD_CTX_free(Pointer)                                                     is native(&libcrypto) {*}
sub EVP_DigestSignInit(Pointer, Pointer, Pointer, Pointer, Pointer --> int32)    is native(&libcrypto) {*}
sub EVP_DigestSign(Pointer, Buf, size_t is rw, Blob, size_t --> int32)           is native(&libcrypto) {*}
sub EVP_sha256(--> Pointer)                                                      is native(&libcrypto) {*}
sub EVP_DigestInit_ex(Pointer, Pointer, Pointer --> int32)                       is native(&libcrypto) {*}
sub EVP_DigestUpdate(Pointer, Blob, size_t --> int32)                            is native(&libcrypto) {*}
sub EVP_DigestFinal_ex(Pointer, Buf, uint32 is rw --> int32)                     is native(&libcrypto) {*}
sub SSL_use_certificate_chain_file(Pointer, Str --> int32)                       is native(&libssl) {*}
sub SSL_use_PrivateKey_file(Pointer, Str, int32 --> int32)                       is native(&libssl) {*}

sub TLS_client_method(--> Pointer)                                               is native(&libssl) {*}
sub SSL_CTX_new(Pointer --> Pointer)                                             is native(&libssl) {*}
sub SSL_CTX_free(Pointer)                                                        is native(&libssl) {*}
sub SSL_CTX_use_certificate_chain_file(Pointer, Str --> int32)                   is native(&libssl) {*}
sub SSL_CTX_use_PrivateKey_file(Pointer, Str, int32 --> int32)                   is native(&libssl) {*}

constant PEM = 1;

# IO::Socket::Async::SSL only accepts certificates for servers. With this one it's added
# to the connection before the server has the opportunity to ask for it
role ClientCertificate[Str $certificate, Str $key] {
    submethod TWEAK(:$ssl) {
        given nativecast Pointer, $ssl {
            SSL_use_certificate_chain_file $_, $certificate;
            SSL_use_PrivateKey_file $_, $key, PEM;
        }
    }
}

# They are tested before because dying while the connection is being created isn't safe
sub with-certificate(Mu:U $class, Str() $certificate, Str() $key) is export {
    my $ctx = SSL_CTX_new TLS_client_method;
    LEAVE SSL_CTX_free $ctx;
    die "Invalid client certificate: $certificate" unless SSL_CTX_use_certificate_chain_file($ctx, $certificate) == 1;
    die "Invalid private key: $key"                unless SSL_CTX_use_PrivateKey_file($ctx, $key, PEM) == 1;
    $class but ClientCertificate[$certificate, $key]
}

class SHA256 {
    has $!ctx = EVP_MD_CTX_new;

    submethod TWEAK { EVP_DigestInit_ex $!ctx, EVP_sha256, Pointer }

    method add(Blob $data) { EVP_DigestUpdate $!ctx, $data, $data.bytes; self }

    method digest(--> Blob) {
        my $digest = buf8.allocate: 32;
        EVP_DigestFinal_ex $!ctx, $digest, my uint32 $;
        EVP_MD_CTX_free $!ctx;
        $digest
    }
}

constant @BASE32 = |("A" .. "Z"), |(2 .. 7);
constant @BASE64 = |("A" .. "Z"), |("a" .. "z"), |(0 .. 9), "-", "_";

constant %BASE32 = @BASE32.antipairs;
constant %BASE64 = @BASE64.antipairs;

sub encode-bits(Blob $data, @alphabet, $bits) {
    $data.list.fmt("%08b", "").comb($bits).map({ @alphabet[:2(.fmt("%-{ $bits }s").subst: " ", "0", :g)] }).join
}

sub base32(Blob $_ --> Str) is export { encode-bits $_, @BASE32, 5 }

sub base64url(Blob $_, Bool :$pad = True --> Str) is export {
    my $encoded = encode-bits $_, @BASE64, 6;
    $encoded ~ "=" x ($pad ?? -$encoded.chars % 4 !! 0)
}

sub decode-bits(Str $_, %values, $bits --> Blob) {
    blob8.new: .comb.map({ %values{$_}.fmt: '%0' ~ $bits ~ 'b' }).join.comb(8).grep(*.chars == 8).map: *.parse-base: 2
}

sub decode-base32(Str $_ --> Blob) is export {
    decode-bits $_, %BASE32, 5
}

sub decode-base64(Str $_ --> Blob) is export {
    decode-bits .trans("+/" => "-_").subst("=", :g), %BASE64, 6
}

sub crc16(Blob $_ --> UInt) {
    (0, |.list).reduce: -> $crc is copy, $byte {
        $crc +^= $byte +< 8;
        $crc = ($crc +& 0x8000 ?? $crc +< 1 +^ 0x1021 !! $crc +< 1) +& 0xFFFF for ^8;
        $crc
    }
}

# An NKey, created from its seed (SU...)
class NKey {
    has Str $.seed is required;
    has $!raw  = decode-base32 $!seed;
    has $!pkey = EVP_PKEY_new_raw_private_key ED25519, Pointer, $!raw.subbuf(2, 32), 32;

    method public-key(--> Str) {
        my $key = buf8.allocate: 32;
        EVP_PKEY_get_raw_public_key $!pkey, $key, my size_t $ = 32;
        # The kind of the key (user, account...) is spread over the two first bytes of the seed
        my $public = buf8.new: ($!raw[0] +& 7) +< 5 +| $!raw[1] +> 3, |$key;
        my $crc    = crc16 $public;
        base32 $public.append: $crc +& 0xFF, $crc +> 8
    }

    method sign(Str() $nonce --> Str) {
        my $signature = buf8.allocate: 64;
        my $data      = $nonce.encode;
        my $ctx       = EVP_MD_CTX_new;
        LEAVE EVP_MD_CTX_free $ctx;
        EVP_DigestSignInit $ctx, Pointer, Pointer, Pointer, $!pkey;
        EVP_DigestSign $ctx, $signature, my size_t $ = 64, $data, $data.bytes;
        base64url $signature, :!pad
    }

    submethod DESTROY { EVP_PKEY_free $_ with $!pkey }
}
