#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

namespace wire {
inline uint16_t crc(const char* bytes, size_t size) {
    uint16_t result = 0xffff;
    for (size_t i = 0; i < size; ++i) {
        result ^= uint16_t(uint8_t(bytes[i])) << 8;
        for (unsigned n = 0; n < 8; ++n)
            result = (result << 1) ^ ((result & 0x8000) ? 0x1021 : 0);
    }
    return result;
}

inline int digit(char value) {
    if (value >= '0' && value <= '9') return value - '0';
    if (value >= 'A' && value <= 'F') return value - 'A' + 10;
    return -1;
}

inline bool hex(const char* data, size_t count, uint32_t& result) {
    result = 0;
    for (size_t i = 0; i < count; ++i) {
        const int n = digit(data[i]);
        if (n < 0) return false;
        result = (result << 4) | n;
    }
    return true;
}

constexpr size_t trailerSize = 6;  // *HHHH and LF

template<size_t N>
inline void finish(char (&line)[N], size_t& size) {
    static_assert(N >= trailerSize, "frame needs space for its checksum");
    if (size > N - trailerSize) {
        size = 0;
        return;
    }
    const uint16_t checksum = crc(line, size);
    line[size++] = '*';
    for (int n = 12; n >= 0; n -= 4) line[size++] = "0123456789ABCDEF"[(checksum >> n) & 15];
    line[size++] = '\n';
}

inline bool valid(const char* line, size_t length) {
    uint32_t check;
    return length > 5 && line[length - 5] == '*' &&
        hex(line + length - 4, 4, check) && crc(line, length - 5) == check;
}

struct Stream {
    uint32_t epoch = 0;
    uint32_t sequence = 0;

    void begin(uint32_t id) { epoch = id; sequence = 0; }

    bool matches(const char* id) const {
        uint32_t value;
        return epoch && hex(id, 8, value) && value == epoch;
    }

    // Only an exact successor is safe. A missed report could be a key-up.
    bool accept(const char* line, size_t size, uint8_t (&bytes)[9]) {
        const size_t count = *line == 'K' ? 8 : *line == 'M' ? 4 : *line == 'P' ? 9 : 0;
        uint32_t next;
        if (!count || size != 17 + 2 * count || !matches(line + 1) ||
            !hex(line + 9, 8, next) || next != sequence + 1) return false;
        for (size_t i = 0; i < count; ++i) {
            uint32_t value;
            if (!hex(line + 17 + i * 2, 2, value)) return false;
            bytes[i] = value;
        }
        sequence = next;
        return true;
    }
};
}
