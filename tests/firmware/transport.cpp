// Host-side checks of the same stream decoder compiled into the ESP32 image.
#include "../../firmware/transport.h"
#include <cassert>
#include <cstdio>

int main() {
    assert(wire::crc("123456789", 9) == 0x29b1);
    char exact[8] = "AB";
    size_t length = 2;
    wire::finish(exact, length);
    assert(length == sizeof(exact) && wire::valid(exact, length - 1));
    length = 3;
    wire::finish(exact, length);
    assert(!length);
    char line[48] = "K0000002A000000010100040000000000";
    size_t n = strlen(line);
    wire::finish(line, n);
    assert(line[n - 1] == '\n');
    assert(wire::valid(line, n - 1));
    assert(!wire::valid(line, n - 2));
    line[21] ^= 1;
    assert(!wire::valid(line, n - 1));
    line[21] ^= 1;
    wire::Stream stream;
    stream.begin(42);
    uint8_t bytes[9] = {};
    assert(stream.accept(line, n - 6, bytes));
    assert(bytes[0] == 1 && bytes[2] == 4 && stream.sequence == 1);
    assert(!stream.accept(line, n - 6, bytes));
    // Drop the key-up, then receive a heartbeat. It must not renew the lease.
    assert(!stream.accept("P0000002A00000003000000000000000000", 35, bytes));
    assert(!stream.accept("P0000002A000000020000000000000000", 33, bytes));
    assert(!stream.accept("M0000002B0000000201000000", 25, bytes));
    assert(!stream.accept("M0000002A00000002XX000000", 25, bytes));
    assert(stream.accept("M0000002A00000002031AFE01", 25, bytes));
    assert(bytes[0] == 3 && bytes[2] == 0xfe);
    assert(stream.accept("P0000002A00000003010004000000000003", 35, bytes));
    assert(bytes[8] == 3 && bytes[0] == 1 && bytes[2] == 4);
    stream.begin(43);
    assert(!stream.matches("0000002A"));
    assert(!stream.accept(line, n - 6, bytes));
    stream.begin(0);
    assert(!stream.matches("00000000"));
    puts("PASS: firmware CRC, dropped release, duplicate, truncation, stale session and heartbeat");
}
