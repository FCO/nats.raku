use JSON::Fast;
use Nats::Message;
use Nats::Data;
unit class Nats::Actions;

has $.nats;

method TOP($/)  { make $<msg-option>.map: *.made }
method line($/) { make ($<head> // $<msg-option>).made }
method head($/) {
    make %(
        :subject(~$<subject>),
        :sid(+$<sid>),
        :size(+$<size>),
        |(:hsize(+$_)    with $<hsize>),
        |(:reply-to(~$_) with $<reply-to>),
    )
}
method msg-option:sym<OK>($/)   { make Nats::Data.new: :type<ok> }
method msg-option:sym<ERR>($/)  { make Nats::Data.new: :type<err>, :data(~$<err-msg>) }
method msg-option:sym<PING>($/) { make Nats::Data.new: :type<ping> }
method msg-option:sym<PONG>($/) { make Nats::Data.new: :type<pong> }
method msg-option:sym<INFO>($/) { make Nats::Data.new: :type<info>, :data(from-json ~$<info>) }
method msg-option:sym<MSG>($/)  { make Nats::Message.new: |$<head>.made, :payload(~$<payload>), :$!nats }
