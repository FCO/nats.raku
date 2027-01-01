# use Grammar::Tracer;
unit grammar Nats::Grammar;

token subject { \S+ }
token TOP {
    [<msg-option> \n*]+
}
# A single control line, without the payload. The client reads the payload directly from the bytes
token line { <head> | <msg-option> }
token sid   { \d+ }
token size  { \d+ }
token hsize { \d+ }
token payload(UInt $size) {
    <(
        # $size is BYTES from NATS wire protocol. . ** {$size} matches
        # CHARACTERS which fails for multi-byte UTF-8 (Olá: 3 chars ≠ 4 bytes).
        # Match characters until their UTF-8 encoded byte count equals $size.
        .*? <?{ $/.Str.encode('utf8').bytes == $size }>
    )>
    <?before \n | $>
    \n
}
token head {
    [
        | "MSG"  \h+ <subject> \h+ <sid> \h+ [ <reply-to=.subject> \h+ <?before \d+ <.eol>> ]? <size>
        | "HMSG" \h+ <subject> \h+ <sid> \h+ [ <reply-to=.subject> \h+ <?before \d+ \h+ \d+ <.eol>> ]? <hsize> \h+ <size>
    ]
    <.eol>
}
token eol { <?before \n | $> }
proto token msg-option     { * }
token msg-option:sym<OK>   { "+OK" }
token msg-option:sym<ERR>  { "-ERR" \h+ $<err-msg>=[\N*] }
token msg-option:sym<PING> { <.sym> }
token msg-option:sym<PONG> { <.sym> }
token msg-option:sym<INFO> { <.sym> \h+ $<info>=[\N*] }
# WORKAROUND(Raku++): this should be {} <payload(+$<head><size>)>, but there the arguments don't see a
# capture inside of another one: https://github.com/ash/rakupp/issues/415
token msg-option:sym<MSG>  { :my UInt $size; <head> \n { $size = +$<head><size> } <payload($size)> }
