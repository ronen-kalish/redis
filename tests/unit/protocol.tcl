start_server {tags {"protocol network"}} {
    test "Handle an empty query" {
        reconnect
        r write "\r\n"
        r flush
        assert_equal "PONG" [r ping]
    }

    test "Negative multibulk length" {
        reconnect
        r write "*-10\r\n"
        r flush
        assert_equal PONG [r ping]
    }

    test "Out of range multibulk length" {
        reconnect
        r write "*3000000000\r\n"
        r flush
        assert_error "*invalid multibulk length*" {r read}
    }

    test "Wrong multibulk payload header" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\nfooz\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    test "Negative multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$-10\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Out of range multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$2000000000\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Non-number multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$blabla\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Multi bulk request not followed by bulk arguments" {
        reconnect
        r write "*1\r\nfoo\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    # The parser keeps a partially parsed command around between reads. A
    # protocol error detected on a later read used to be recorded on that
    # carried over command but never reported, leaving the client hanging
    # while its query buffer kept growing. Send the header and the offending
    # part in two separate writes so they land in two different reads.
    test "Protocol error is reported when the command is split across reads" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n"
        r flush
        after 100
        r write "fooz\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    test "Invalid bulk length is reported when the command is split across reads" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n"
        r flush
        after 100
        r write "\$blabla\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    # PROTO_INLINE_MAX_SIZE is 64k. A bulk count string longer than that has to
    # be rejected instead of being buffered up to the query buffer limit. The
    # header necessarily spans several reads, so this only works once an error
    # found on a later read is actually reported.
    test "Too big bulk count string" {
        reconnect
        r write "*1\r\n\$"
        r flush
        r write [string repeat 1 [expr {64*1024+16}]]
        r flush
        assert_error "*too big bulk count string*" {r read}
    }

    test "Too big multibulk count string" {
        reconnect
        r write "*"
        r flush
        r write [string repeat 1 [expr {64*1024+16}]]
        r flush
        assert_error "*too big mbulk count string*" {r read}
    }

    test "Too big inline request" {
        reconnect
        r write [string repeat A [expr {64*1024+16}]]
        r flush
        assert_error "*too big inline request*" {r read}
    }

    test "Generic wrong number of args" {
        reconnect
        assert_error "*wrong*arguments*ping*" {r ping x y z}
    }

    test "Unbalanced number of quotes" {
        reconnect
        r write "set \"\"\"test-key\"\"\" test-value\r\n"
        r write "ping\r\n"
        r flush
        assert_error "*unbalanced*" {r read}
    }

    set c 0
    foreach seq [list "\x00" "*\x00" "$\x00"] {
        incr c
        test "Protocol desync regression test #$c" {
            if {$::tls} {
                set s [::tls::socket [srv 0 host] [srv 0 port]]
            } else {
                set s [socket [srv 0 host] [srv 0 port]]
            }
            puts -nonewline $s $seq
            set payload [string repeat A 1024]"\n"
            set test_start [clock seconds]
            set test_time_limit 30
            while 1 {
                if {[catch {
                    puts -nonewline $s payload
                    flush $s
                    incr payload_size [string length $payload]
                }]} {
                    set retval [gets $s]
                    close $s
                    break
                } else {
                    set elapsed [expr {[clock seconds]-$test_start}]
                    if {$elapsed > $test_time_limit} {
                        close $s
                        error "assertion:Redis did not closed connection after protocol desync"
                    }
                }
            }
            set retval
        } {*Protocol error*}
    }
    unset c

    # recover the broken connection
    reconnect
    r ping

    # raw RESP response tests
    r readraw 1

    set nullres {*-1}
    if {$::force_resp3} {
        set nullres {_}
    }

    test "raw protocol response" {
        r srandmember nonexisting_key
    } "$nullres"

    r deferred 1

    test "raw protocol response - deferred" {
        r srandmember nonexisting_key
        r read
    } "$nullres"

    test "raw protocol response - multiline" {
        r sadd ss a
        assert_equal [r read] {:1}
        r srandmember ss 100
        assert_equal [r read] {*1}
        assert_equal [r read] {$1}
        assert_equal [r read] {a}
    }

    test "bulk reply protocol" {
        # value=2 (int encoding)
        r set crlf 2
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 7] "\$1\r\n2\r\n"

        # value=2147483647 (int encoding)
        r set crlf 2147483647
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 17] "\$10\r\n2147483647\r\n"

        # value=-2147483648 (int encoding)
        r set crlf -2147483648
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 18] "\$11\r\n-2147483648\r\n"

        # value=-9223372036854775809 (embstr encoding)
        r set crlf -9223372036854775809
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 27] "\$20\r\n-9223372036854775809\r\n"

        # value=9223372036854775808 (embstr encoding)
        r set crlf 9223372036854775808
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 26] "\$19\r\n9223372036854775808\r\n"

        # normal sds (embstr encoding)
        r set crlf aaaaaaaaaaaaaaaa
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 23] "\$16\r\naaaaaaaaaaaaaaaa\r\n"

        # normal sds (raw string encoding) with 45 'a'
        set rawstr [string repeat "a" 45]
        r set crlf $rawstr
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 52] "\$45\r\n$rawstr\r\n"

        r del crlf
        assert_equal [r rawread 4] ":1\r\n"
    }

    # restore connection settings
    r readraw 0
    r deferred 0

    # check the connection still works
    assert_equal [r ping] {PONG}

    test {RESP3 attributes} {
        r hello 3
        assert_equal {Some real reply following the attribute} [r debug protocol attrib]
        assert_equal {key-popularity {key:123 90}} [r attributes]

        # make sure attributes are not kept from previous command
        r ping
        assert_error {*attributes* no such element in array} {r attributes}

        # restore state
        r hello 2
        set _ ""
    } {} {needs:debug resp3}

    test {RESP3 attributes readraw} {
        r hello 3
        r readraw 1
        r deferred 1

        r debug protocol attrib
        assert_equal [r read] {|1}
        assert_equal [r read] {$14}
        assert_equal [r read] {key-popularity}
        assert_equal [r read] {*2}
        assert_equal [r read] {$7}
        assert_equal [r read] {key:123}
        assert_equal [r read] {:90}
        assert_equal [r read] {$39}
        assert_equal [r read] {Some real reply following the attribute}

        # restore state
        r readraw 0
        r deferred 0
        r hello 2
        set _ {}
    } {} {needs:debug resp3}

    test {RESP3 attributes on RESP2} {
        r hello 2
        set res [r debug protocol attrib]
        set _ $res
    } {Some real reply following the attribute} {needs:debug}

    test "test big number parsing" {
        r hello 3
        r debug protocol bignum
    } {1234567999999999999999999999999999999} {needs:debug resp3}

    test "test bool parsing" {
        r hello 3
        assert_equal [r debug protocol true] 1
        assert_equal [r debug protocol false] 0
        r hello 2
        assert_equal [r debug protocol true] 1
        assert_equal [r debug protocol false] 0
        set _ {}
    } {} {needs:debug resp3}

    test "test verbatim str parsing" {
        r hello 3
        r debug protocol verbatim
    } "This is a verbatim\nstring" {needs:debug resp3}

    test "test large number of args" {
        r flushdb
        set args [split [string trim [string repeat "k v " 10000]]]
        lappend args "{k}2" v2
        r mset {*}$args
        assert_equal [r get "{k}2"] v2
    }
    
    test "test argument rewriting - issue 9598" {
        # INCRBYFLOAT uses argument rewriting for correct float value propagation.
        # We use it to make sure argument rewriting works properly. It's important 
        # this test is run under valgrind to verify there are no memory leaks in 
        # arg buffer handling.
        r flushdb

        # Test normal argument handling
        r set k 0
        assert_equal [r incrbyfloat k 1.0] 1
        
        # Test argument handing in multi-state buffers
        r multi
        r incrbyfloat k 1.0
        assert_equal [r exec] 2
    }

}

start_server {tags {"regression"}} {
    test "Regression for a crash with blocking ops and pipelining" {
        set rd [redis_deferring_client]
        set fd [r channel]
        set proto "*3\r\n\$5\r\nBLPOP\r\n\$6\r\nnolist\r\n\$1\r\n0\r\n"
        puts -nonewline $fd $proto$proto
        flush $fd
        set res {}

        $rd rpush nolist a
        $rd read
        $rd rpush nolist a
        $rd read
        $rd close
    }
}

start_server {tags {"regression"}} {
    test "Regression for a crash with cron release of client arguments" {
        r write "*3\r\n"
        r flush
        after 3000 ;# wait for c->argv to be released due to timeout
        r write "\$3\r\nSET\r\n\$3\r\nkey\r\n\$1\r\n0\r\n"
        r flush
        r read
    } {OK}
}

# Binary number elements in requests (negotiated with HELLO 4): the command
# (and subcommand) can be sent as an index instead of a string.
proc binary_cmd_ids {} {
    set fd [open "src/command_ids.h" r]
    set data [read $fd]
    close $fd
    set ids {}
    foreach {m name idx nsubs subs} [regexp -all -inline {\{"([^"]+)", (\d+), (\d+), (\w+)\}} $data] {
        dict set ids $name $idx
    }
    set subs {}
    foreach {m cname body} [regexp -all -inline {binCmdSubs_(\w+)\[\] = \{([^\}]*)\}} $data] {
        dict set subs $cname [regexp -all -inline {[^",]+} $body]
    }
    return [list $ids $subs]
}

proc bin_num {v width {signed 0}} {
    set d [expr {[lsearch {1 2 4 8} $width] | ($signed ? 4 : 0)}]
    set fmt [dict get {1 c 2 s 4 i 8 w} $width]
    return "^[binary format c $d][binary format $fmt $v]"
}

proc bin_cmd {args} {
    # args: list of elements, each either {bin <bytes>} or a plain string
    set out "*[llength $args]\r\n"
    foreach a $args {
        if {[lindex $a 0] eq "bin"} {
            append out [lindex $a 1]
        } else {
            append out "\$[string length $a]\r\n$a\r\n"
        }
    }
    return $out
}

start_server {tags {"protocol network"}} {
    lassign [binary_cmd_ids] ids subs
    proc cid {name} {upvar ids ids; list bin [bin_num [dict get $ids $name] 2]}
    proc sid {cname sub} {upvar subs subs; list bin [bin_num [lsearch [dict get $subs $cname] $sub] 1]}

    test "HELLO 4 is accepted and reports the command table hash" {
        reconnect
        set res [r hello 4]
        assert_equal 4 [dict get $res proto]
        assert {[dict exists $res cmdtable]}
        # HELLO 3 drops the capability, and it does not report the hash.
        set res [r hello 3]
        assert_equal 3 [dict get $res proto]
        assert {![dict exists $res cmdtable]}
    }

    test "Binary elements are a protocol error without HELLO 4" {
        reconnect
        r write [bin_cmd [cid get] key]
        r flush
        assert_error "*expected '$', got '^'*" {r read}

        reconnect
        r hello 4
        r hello 3
        r write [bin_cmd [cid get] key]
        r flush
        assert_error "*expected '$', got '^'*" {r read}
    }

    test "Command and subcommand sent as binary ids" {
        reconnect
        r hello 4
        set id [r client id]
        r write [bin_cmd [cid set] key value]
        r write [bin_cmd [cid get] key]
        r write [bin_cmd [cid client] [sid client id]]
        r flush
        assert_equal OK [r read]
        assert_equal value [r read]
        assert_equal $id [r read]
    }

    test "Binary command ids can be mixed with strings" {
        reconnect
        r hello 4
        set id [r client id]
        r write [bin_cmd [cid client] id]
        r write [bin_cmd client [sid client id]]
        r write [bin_cmd GET [cid get]]
        r flush
        assert_equal $id [r read]
        assert_error "*unknown subcommand*" {r read}
        assert_equal {} [r read]
    }

    test "Binary numbers of any width are sent to commands as decimal strings" {
        reconnect
        r hello 4
        foreach {width signed v} {1 0 200 2 0 60000 4 0 4000000000 8 0 12345678901234 1 1 -5 8 1 -1} {
            r write [bin_cmd [cid set] key [list bin [bin_num $v $width $signed]]]
            r flush
            assert_equal OK [r read]
            assert_equal $v [r get key]
        }
    }

    test "Binary requests split in arbitrary places" {
        reconnect
        r hello 4
        set id [r client id]
        set req [bin_cmd [cid set] key value][bin_cmd [cid client] [sid client id]]
        foreach ch [split $req ""] {
            r write $ch
            r flush
            after 1
        }
        assert_equal OK [r read]
        assert_equal $id [r read]
    }

    test "Invalid binary ids and descriptors are protocol errors" {
        foreach req [list \
            [bin_cmd [list bin [bin_num 60000 2]]] \
            [bin_cmd [list bin [bin_num -1 1 1]]] \
            [bin_cmd [cid client] [list bin [bin_num 200 1]]] \
            [bin_cmd [list bin "^[binary format c 8]x"]]] {
            reconnect
            r hello 4
            r write $req
            r flush
            assert_error "*invalid binary number*" {r read}
        }
    }

    test "Binary commands in MULTI/EXEC" {
        reconnect
        r hello 4
        r write [bin_cmd [cid multi]]
        r write [bin_cmd [cid set] a b]
        r write [bin_cmd [cid get] a]
        r write [bin_cmd [cid exec]]
        r flush
        assert_equal OK [r read]
        assert_equal QUEUED [r read]
        assert_equal QUEUED [r read]
        assert_equal {OK b} [r read]
    }
}
