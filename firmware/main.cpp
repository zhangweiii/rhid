#include <Arduino.h>
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>
#include <atomic>
#include "version.h"
#include "nimble/porting/nimble/include/nimble/nimble_port.h"
#include "nimble/nimble/host/include/host/ble_hs.h"
#include "nimble/nimble/host/include/host/ble_store.h"

// 两个独立的 HID 报告。BLE 的 Report Reference 携带 ID，数据本身不带 ID。
static uint8_t reportMap[] = {
    // 键盘：修饰键、保留字节、六个普通键；输出报告承载指示灯。
    0x05,0x01, 0x09,0x06, 0xA1,0x01, 0x85,0x01,
    0x05,0x07, 0x19,0xE0, 0x29,0xE7, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x08, 0x81,0x02, 0x75,0x08, 0x95,0x01, 0x81,0x01,
    0x19,0x00, 0x29,0x73, 0x15,0x00, 0x25,0x73, 0x95,0x06, 0x81,0x00,
    0x05,0x08, 0x19,0x01, 0x29,0x05, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x05, 0x91,0x02, 0x75,0x03, 0x95,0x01, 0x91,0x01, 0xC0,
    // 鼠标：五个按键和带符号的相对 X、Y、垂直滚轮。
    0x05,0x01, 0x09,0x02, 0xA1,0x01, 0x85,0x02, 0x09,0x01, 0xA1,0x00,
    0x05,0x09, 0x19,0x01, 0x29,0x05, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x05, 0x81,0x02, 0x75,0x03, 0x95,0x01, 0x81,0x01,
    0x05,0x01, 0x09,0x30, 0x09,0x31, 0x09,0x38, 0x15,0x81, 0x25,0x7F,
    0x75,0x08, 0x95,0x03, 0x81,0x06, 0xC0,0xC0
};

static NimBLECharacteristic *keyboard, *mouse;
enum class WakeKind : uint8_t { none, mouse, key };
struct Peer {
    uint16_t handle = BLE_HS_CONN_HANDLE_NONE;
    uint32_t token = 0;
    unsigned subscriptions = 0;
    bool encrypted = false;
    bool closing = false;
    std::string address;
    std::string name;
    bool nameRequested = false;
    bool nameComplete = false;
    WakeKind wakeKind = WakeKind::none;
    uint32_t wakeUntil = 0;
    unsigned ready() const { return encrypted && !closing ? subscriptions : 0; }
};

static Peer peers[CONFIG_BT_NIMBLE_MAX_CONNECTIONS];
static NimBLEAddress bonds[CONFIG_BT_NIMBLE_MAX_BONDS];
static int bondCount;
static Peer* active;
static uint32_t nextToken, lastPing;
static uint8_t keyState[8], mouseState[4];

// 连接回调和串口指令都在 NimBLE 主机事件队列执行，句柄复用不会把报告发给新连接。
static ble_npl_event serialEvent;
static std::atomic<bool> queued{false};
static uint8_t inputBatch[128];
static size_t inputSize;
static constexpr size_t maxNameBytes = 64;
static char nameReply[32 + 2 * maxNameBytes];
static size_t nameReplySize;
static char reply[112 + 36 * CONFIG_BT_NIMBLE_MAX_CONNECTIONS + 18 * CONFIG_BT_NIMBLE_MAX_BONDS + sizeof(nameReply)];
static size_t replySize;
static void pollSerial(ble_npl_event*);

static bool sameAddress(const std::string& a, const char* b) {
    if (a.size() != 17) return false;
    for (size_t i = 0; i < 17; ++i) {
        char ca = a[i], cb = b[i];
        if (ca >= 'A' && ca <= 'F') ca += 'a' - 'A';
        if (cb >= 'A' && cb <= 'F') cb += 'a' - 'A';
        if (ca != cb) return false;
    }
    return true;
}

static void refreshBonds() {
    bondCount = 0;
    const int total = NimBLEDevice::getNumBonds();
    for (int i = 0; i < total && bondCount < CONFIG_BT_NIMBLE_MAX_BONDS; ++i) {
        const NimBLEAddress addr = NimBLEDevice::getBondedAddress(i);
        if (!addr.isNull()) bonds[bondCount++] = addr;
    }
}

static Peer* findPeer(uint16_t handle) {
    for (auto& peer : peers) if (peer.handle == handle) return &peer;
    return nullptr;
}

// GAP Device Name (0x2A00) 由对端决定是否公开。回调只更新发起请求的那次连接。
static int readPeerName(uint16_t handle, const ble_gatt_error* error, ble_gatt_attr* attr, void* arg) {
    auto* peer = findPeer(handle);
    if (!peer || peer->token != reinterpret_cast<uintptr_t>(arg)) return 0;
    if (error->status || !attr) {
        peer->nameComplete = true;
        return 0;
    }
    if (attr->offset > peer->name.size() || attr->offset >= maxNameBytes) return 0;
    char part[maxNameBytes];
    const size_t available = OS_MBUF_PKTLEN(attr->om);
    const size_t count = std::min(available, maxNameBytes - attr->offset);
    if (!os_mbuf_copydata(attr->om, 0, count, part)) {
        peer->name.resize(attr->offset);
        peer->name.append(part, count);
    }
    return 0;
}

static int foundPeerName(uint16_t handle, const ble_gatt_error* error, ble_gatt_attr* attr, void* arg) {
    auto* peer = findPeer(handle);
    if (!peer || peer->token != reinterpret_cast<uintptr_t>(arg) || peer->nameComplete) return 0;
    if (!error->status && attr) {
        readPeerName(handle, error, attr, arg);
        if (peer->name.size() < maxNameBytes && OS_MBUF_PKTLEN(attr->om) >= ble_att_mtu(handle) - 4 &&
            ble_gattc_read_long(handle, attr->handle, peer->name.size(), readPeerName, arg) == 0)
            return BLE_HS_EDONE;
    }
    peer->nameComplete = true;
    return 0;
}

static void queryName(Peer* peer) {
    if (!peer) return;
    if (peer->encrypted && !peer->nameRequested) {
        static const ble_uuid16_t uuid = BLE_UUID16_INIT(0x2a00);
        peer->nameRequested = ble_gattc_read_by_uuid(peer->handle, 1, 0xffff, &uuid.u, foundPeerName,
                                                   reinterpret_cast<void*>(uintptr_t(peer->token))) == 0;
    }
    nameReplySize = snprintf(nameReply, sizeof(nameReply), "RHIDN %lu ", (unsigned long)peer->token);
    if (!peer->nameComplete || peer->name.empty()) nameReply[nameReplySize++] = peer->nameComplete ? '-' : '?';
    else {
        static const char digits[] = "0123456789ABCDEF";
        for (uint8_t c : peer->name) {
            nameReply[nameReplySize++] = digits[c >> 4];
            nameReply[nameReplySize++] = digits[c & 15];
        }
    }
    nameReply[nameReplySize++] = '\n';
}

static void finishWake(Peer& peer) {
    const WakeKind kind = peer.wakeKind;
    peer.wakeKind = WakeKind::none;
    if (kind == WakeKind::none || peer.handle == BLE_HS_CONN_HANDLE_NONE) return;
    const unsigned mask = peer.ready();
    bool ok = true;
    if (kind == WakeKind::mouse && (mask & 2)) {
        const uint8_t back[4] = {0, uint8_t(-1), 0, 0};
        ok = mouse->notify(back, sizeof(back), peer.handle);
    } else if (kind == WakeKind::key && (mask & 1)) {
        const uint8_t up[8] = {};
        ok = keyboard->notify(up, sizeof(up), peer.handle);
    }
    if (!ok) {
        peer.closing = true;
        NimBLEDevice::getServer()->disconnect(peer.handle);
    }
}

static void releaseInputs() {
    if (!active) return;
    Peer* old = active;
    active = nullptr;
    memset(keyState, 0, sizeof(keyState));
    memset(mouseState, 0, sizeof(mouseState));
    const auto mask = old->ready();
    const bool keys = !(mask & 1) || keyboard->notify(keyState, sizeof(keyState), old->handle);
    const bool buttons = !(mask & 2) || mouse->notify(mouseState, sizeof(mouseState), old->handle);
    if (!keys || !buttons) {
        old->closing = true;
        NimBLEDevice::getServer()->disconnect(old->handle);
    }
}

class ConnectionEvents : public NimBLEServerCallbacks {
    void onConnect(NimBLEServer* server, NimBLEConnInfo& info) override {
        auto* peer = findPeer(BLE_HS_CONN_HANDLE_NONE);
        if (!peer) {
            server->disconnect(info.getConnHandle());
            return;
        }
        peer->handle = info.getConnHandle();
        if (++nextToken == 0) ++nextToken;
        peer->token = nextToken;
        peer->address = info.getIdAddress().toString();
        NimBLEDevice::startSecurity(peer->handle);
        if (server->getConnectedCount() < CONFIG_BT_NIMBLE_MAX_CONNECTIONS)
            NimBLEDevice::startAdvertising();
    }
    void onIdentity(NimBLEConnInfo& info) override {
        if (auto* peer = findPeer(info.getConnHandle())) peer->address = info.getIdAddress().toString();
        refreshBonds();
    }
    void onAuthenticationComplete(NimBLEConnInfo& info) override {
        if (auto* peer = findPeer(info.getConnHandle())) {
            peer->encrypted = info.isEncrypted();
            peer->address = info.getIdAddress().toString();
            if (peer == active && !peer->encrypted) releaseInputs();
            if (!peer->encrypted) peer->wakeKind = WakeKind::none;
        }
        refreshBonds();
        // 配对写入解析列表时 ble_hs_pvcy_add_entry 会暂停广播，认证结束后需恢复。
        if (NimBLEDevice::getServer()->getConnectedCount() < CONFIG_BT_NIMBLE_MAX_CONNECTIONS)
            NimBLEDevice::startAdvertising();
    }
    void onDisconnect(NimBLEServer*, NimBLEConnInfo& info, int) override {
        if (auto* peer = findPeer(info.getConnHandle())) {
            peer->encrypted = false;
            if (peer == active) releaseInputs();
            *peer = Peer{};
        }
        refreshBonds();
        NimBLEDevice::startAdvertising();
    }
};

// NimBLE 2.3.7 的 ble_gatts_peer_cl_sup_feat_update/bonding_restored 未将解析后的
// PUBLIC_ID/RANDOM_ID 归一化为 PUBLIC/RANDOM，且删除不存在的 CSFC 记录时直接把
// BLE_HS_ENOENT(5) 当作 ATT 错误 0x05(Insufficient Authentication) 返回，导致 BlueZ 误触发
// MITM 重配对并在 REPEAT_PAIRING 回调里把刚保存好的 LTK 清空。
static void normalizePeerAddrType(ble_addr_t& addr) {
    if (addr.type == BLE_ADDR_PUBLIC_ID) addr.type = BLE_ADDR_PUBLIC;
    else if (addr.type == BLE_ADDR_RANDOM_ID) addr.type = BLE_ADDR_RANDOM;
}

extern "C" {
int __real_ble_store_read_csfc(const struct ble_store_key_csfc* key, struct ble_store_value_csfc* out_value);
int __real_ble_store_write_csfc(const struct ble_store_value_csfc* value);
int __real_ble_store_delete_csfc(const struct ble_store_key_csfc* key);

int __wrap_ble_store_read_csfc(const struct ble_store_key_csfc* key, struct ble_store_value_csfc* out_value) {
    struct ble_store_key_csfc normalized = *key;
    normalizePeerAddrType(normalized.peer_addr);
    return __real_ble_store_read_csfc(&normalized, out_value);
}

int __wrap_ble_store_write_csfc(const struct ble_store_value_csfc* value) {
    struct ble_store_value_csfc normalized = *value;
    normalizePeerAddrType(normalized.peer_addr);
    (void)__real_ble_store_write_csfc(&normalized);
    return 0;
}

int __wrap_ble_store_delete_csfc(const struct ble_store_key_csfc* key) {
    struct ble_store_key_csfc normalized = *key;
    normalizePeerAddrType(normalized.peer_addr);
    (void)__real_ble_store_delete_csfc(&normalized);
    return 0;
}
}

class DeviceEvents : public NimBLEDeviceCallbacks {
    int onStoreStatus(struct ble_store_status_event* event, void* arg) override {
        if (event->event_code != BLE_STORE_EVENT_OVERFLOW) {
            return ble_store_util_status_rr(event, arg);
        }
        // RPA/CSFC 辅助缓存满时直接放弃写入，避免 NimBLE 默认淘汰策略误删已配对设备。
        if (event->overflow.obj_type == BLE_STORE_OBJ_TYPE_PEER_ADDR ||
            event->overflow.obj_type == BLE_STORE_OBJ_TYPE_CSFC) {
            return BLE_HS_ESTORE_CAP;
        }
        // NimBLE 在广播期间调用 ble_gap_unpair 淘汰旧记录会返回 BLE_HS_EBUSY，需先暂停广播。
        const bool wasAdvertising = NimBLEDevice::getAdvertising()->isAdvertising();
        if (wasAdvertising) NimBLEDevice::stopAdvertising();
        int rc;
        if (event->overflow.obj_type == BLE_STORE_OBJ_TYPE_OUR_SEC ||
            event->overflow.obj_type == BLE_STORE_OBJ_TYPE_PEER_SEC) {
            rc = ble_gap_unpair_oldest_except(&event->overflow.value->sec.peer_addr);
        } else {
            rc = ble_store_util_status_rr(event, arg);
        }
        if (wasAdvertising && NimBLEDevice::getServer()->getConnectedCount() < CONFIG_BT_NIMBLE_MAX_CONNECTIONS) {
            NimBLEDevice::startAdvertising();
        }
        refreshBonds();
        return rc;
    }
};

class ReportEvents : public NimBLECharacteristicCallbacks {
    void onSubscribe(NimBLECharacteristic* report, NimBLEConnInfo& info, uint16_t value) override {
        auto* peer = findPeer(info.getConnHandle());
        if (!peer) return;
        const unsigned bit = report == keyboard ? 1 : 2;
        if (value & 1) peer->subscriptions |= bit;
        else {
            if (peer == active && (peer->subscriptions & bit)) releaseInputs();
            peer->subscriptions &= ~bit;
            if ((bit == 1 && peer->wakeKind == WakeKind::key) ||
                (bit == 2 && peer->wakeKind == WakeKind::mouse)) peer->wakeKind = WakeKind::none;
        }
    }
    void onRead(NimBLECharacteristic* report, NimBLEConnInfo& info) override {
        const uint8_t zeros[8] = {};
        const uint8_t* data = report == keyboard ? keyState : mouseState;
        report->setValue(active && active->handle == info.getConnHandle() ? data : zeros,
                         report == keyboard ? sizeof(keyState) : sizeof(mouseState));
    }
};

static Peer* singlePeer() {
    Peer* only = nullptr;
    for (auto& peer : peers) {
        if (!peer.token) continue;
        if (only) return nullptr;
        only = &peer;
    }
    return only;
}

static void status() {
    const size_t limit = sizeof(reply) - sizeof(nameReply);
    auto append = [&](int written) {
        if (written > 0) {
            const size_t space = replySize < limit ? limit - 1 - replySize : 0;
            replySize += std::min<size_t>(written, space);
        }
    };
    replySize = 0;
    append(snprintf(reply, limit, "RHIDV " RHID_FIRMWARE_REVISION "\nRHID2 %lu",
                    (unsigned long)(active ? active->token : 0)));
    for (size_t i = 0; i < CONFIG_BT_NIMBLE_MAX_CONNECTIONS; ++i) {
        const auto& p = peers[i];
        if (p.token) {
            append(snprintf(reply + replySize, limit - replySize, " %u/%lu/%u/%.17s",
                            unsigned(i + 1), (unsigned long)p.token, p.ready(), p.address.c_str()));
        }
    }
    append(snprintf(reply + replySize, limit - replySize, "\nRHIDB"));
    for (int i = 0; i < bondCount; ++i) {
        append(snprintf(reply + replySize, limit - replySize, " %.17s", bonds[i].toString().c_str()));
    }
    // 旧版 Mac 客户端在恰好一台设备连接时仍可使用。
    const Peer* only = singlePeer();
    append(snprintf(reply + replySize, limit - replySize, "\nRHID1 %u %lu %u\n",
                    only ? only->ready() : 0, (unsigned long)(only ? only->token : 0),
                    unsigned(only && active == only)));
}

static void arm(Peer* peer) {
    releaseInputs();
    if (peer) finishWake(*peer);
    if (peer && peer->ready()) {
        lastPing = millis();
        active = peer;
    }
    status();
}

static int hexDigit(char value) {
    if (value >= '0' && value <= '9') return value - '0';
    if (value >= 'A' && value <= 'F') return value - 'A' + 10;
    return -1;
}

static void unpair(const char* hex) {
    uint8_t bytes[6];
    for (size_t i = 0; i < 6; ++i) {
        const int hi = hexDigit(hex[i * 2]), lo = hexDigit(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return;
        bytes[i] = (hi << 4) | lo;
    }
    char target[18];
    snprintf(target, sizeof(target), "%02x:%02x:%02x:%02x:%02x:%02x",
             bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5]);
    for (auto& peer : peers) {
        if (peer.token && sameAddress(peer.address, target)) {
            if (&peer == active) releaseInputs();
            peer.wakeKind = WakeKind::none;
        }
    }
    refreshBonds();
    // NimBLE 在广播进行期间调用 ble_gap_unpair 清除含 IRK 的配对会返回 BLE_HS_EBUSY，需先暂停广播。
    const bool wasAdvertising = NimBLEDevice::getAdvertising()->isAdvertising();
    if (wasAdvertising) NimBLEDevice::stopAdvertising();
    bool deleted = false;
    for (int i = 0; i < bondCount; ++i) {
        if (sameAddress(bonds[i].toString(), target)) {
            if (NimBLEDevice::deleteBond(bonds[i])) deleted = true;
        }
    }
    for (auto& peer : peers) {
        if (peer.token && !peer.closing && sameAddress(peer.address, target)) {
            if (NimBLEDevice::getServer()->disconnect(peer.handle) || deleted) peer.closing = true;
        }
    }
    if (wasAdvertising && NimBLEDevice::getServer()->getConnectedCount() < CONFIG_BT_NIMBLE_MAX_CONNECTIONS) {
        NimBLEDevice::startAdvertising();
    }
    refreshBonds();
    status();
}

static void handleLine(const char* line, size_t size) {
    if (size == 1) {
        switch (line[0]) {
            case 'P': lastPing = millis(); status(); break;
            case '?': status(); break;
            case 'A': arm(singlePeer()); break;
            case 'R': releaseInputs(); break;
        }
        return;
    }
    if (line[0] == 'U' && size == 13) {
        unpair(line + 1);
        return;
    }
    if ((line[0] == 'A' || line[0] == 'D' || line[0] == 'N') && size == 9) {
        uint32_t token = 0;
        for (size_t i = 1; i < size; ++i) {
            const int digit = hexDigit(line[i]);
            if (digit < 0) return;
            token = (token << 4) | digit;
        }
        Peer* selected = nullptr;
        for (auto& peer : peers) if (token && peer.token == token) selected = &peer;
        if (line[0] == 'N') { queryName(selected); return; }
        if (line[0] == 'A') {
            arm(selected);
        } else {
            if (selected && !selected->closing) {
                if (selected == active) releaseInputs();
                selected->closing = NimBLEDevice::getServer()->disconnect(selected->handle);
            }
            status();
        }
        return;
    }
    // 定向防休眠脉冲：不切换 active，由固件自动在短暂间隔后归位或松键。
    if (line[0] == 'W' && ((size == 10 && line[1] == 'M') || (size == 14 && line[1] == 'K'))) {
        uint32_t token = 0;
        for (size_t i = 2; i < 10; ++i) {
            const int digit = hexDigit(line[i]);
            if (digit < 0) return;
            token = (token << 4) | digit;
        }
        Peer* selected = nullptr;
        for (auto& peer : peers) if (token && peer.token == token) selected = &peer;
        if (!selected || selected == active || selected->wakeKind != WakeKind::none) return;
        if (line[1] == 'M') {
            if (!(selected->ready() & 2)) return;
            const uint8_t step[4] = {0, 1, 0, 0};
            if (mouse->notify(step, sizeof(step), selected->handle)) {
                selected->wakeKind = WakeKind::mouse;
                selected->wakeUntil = millis() + 40;
            } else {
                selected->closing = true;
                NimBLEDevice::getServer()->disconnect(selected->handle);
            }
        } else {
            if (!(selected->ready() & 1)) return;
            int mhi = hexDigit(line[10]), mlo = hexDigit(line[11]);
            int uhi = hexDigit(line[12]), ulo = hexDigit(line[13]);
            if (mhi < 0 || mlo < 0 || uhi < 0 || ulo < 0) return;
            const uint8_t mod = (mhi << 4) | mlo;
            const uint8_t usage = (uhi << 4) | ulo;
            if ((!mod && !usage) || usage > 0x73) return;
            const uint8_t press[8] = {mod, 0, usage, 0, 0, 0, 0, 0};
            if (keyboard->notify(press, sizeof(press), selected->handle)) {
                selected->wakeKind = WakeKind::key;
                selected->wakeUntil = millis() + 30;
            } else {
                selected->closing = true;
                NimBLEDevice::getServer()->disconnect(selected->handle);
            }
        }
        return;
    }
    if (!active) return;
    const unsigned mask = active->ready();
    const bool isKey = line[0] == 'K' && size == 17 && (mask & 1);
    const bool isMouse = line[0] == 'M' && size == 9 && (mask & 2);
    if (!isKey && !isMouse) return;
    uint8_t bytes[8];
    const size_t count = (size - 1) / 2;
    for (size_t i = 0; i < count; ++i) {
        int hi = hexDigit(line[1 + i * 2]), lo = hexDigit(line[2 + i * 2]);
        if (hi < 0 || lo < 0) return;
        bytes[i] = (hi << 4) | lo;
    }
    auto* report = isKey ? keyboard : mouse;
    if (!report->notify(bytes, count, active->handle)) {
        releaseInputs();
        return;
    }
    if (isKey) memcpy(keyState, bytes, sizeof(keyState));
    else mouseState[0] = bytes[0];  // 读取状态时不重放相对移动或滚轮。

}

void setup() {
    Serial.setTxBufferSize(768);
    Serial.begin(115200);
    NimBLEDevice::init("XIAO RHID");
    static DeviceEvents deviceEvents;
    NimBLEDevice::setDeviceCallbacks(&deviceEvents);
    NimBLEDevice::setSecurityAuth(true, false, true);
    NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
    refreshBonds();
    auto* server = NimBLEDevice::createServer();
    static ConnectionEvents connections;
    server->setCallbacks(&connections);
    static NimBLEHIDDevice hid(server);
    keyboard = hid.getInputReport(1);
    hid.getOutputReport(1);
    mouse = hid.getInputReport(2);
    keyboard->setValue(keyState, sizeof(keyState));
    mouse->setValue(mouseState, sizeof(mouseState));
    static ReportEvents reports;
    keyboard->setCallbacks(&reports);
    mouse->setCallbacks(&reports);
    hid.setManufacturer("Seeed Studio XIAO");
    hid.setPnp(0x02, USB_VID, USB_PID, 0x0100);
    hid.setHidInfo(0, 0x02);
    hid.setReportMap(reportMap, sizeof(reportMap));
    hid.startServices();
    hid.setBatteryLevel(100);
    auto* advertising = NimBLEDevice::getAdvertising();
    advertising->setAppearance(HID_KEYBOARD);
    advertising->addServiceUUID(hid.getHidService()->getUUID());
    advertising->setName("XIAO RHID");
    nextToken = esp_random();
    ble_npl_event_init(&serialEvent, pollSerial, nullptr);
    NimBLEDevice::startAdvertising();
}

static void pollSerial(ble_npl_event*) {
    static char line[17];
    static size_t used;
    static bool overflow;
    if (active && millis() - lastPing > 1200)
        releaseInputs();
    const uint32_t now = millis();
    for (auto& peer : peers) {
        if (peer.wakeKind != WakeKind::none && int32_t(now - peer.wakeUntil) >= 0)
            finishWake(peer);
    }
    for (size_t i = 0; i < inputSize; ++i) {
        const int c = inputBatch[i];
        if (c == '\n') {
            if (!overflow && used) handleLine(line, used);
            used = 0;
            overflow = false;
        } else if (used < sizeof(line)) {
            line[used++] = char(c);
        } else {
            overflow = true;
        }
    }
    queued = false;
}

void loop() {
    static uint32_t lastPoll;
    // USB-Serial/JTAG 的写和中断在 Arduino 一侧执行，整帧提交以避免短写之间丢字节。
    if (!queued.load()) {
        if (nameReplySize) {
            memcpy(reply + replySize, nameReply, nameReplySize);
            replySize += nameReplySize;
            nameReplySize = 0;
        }
        if (replySize) {
            Serial.write(reinterpret_cast<const uint8_t*>(reply), replySize);
            replySize = 0;
        }
        inputSize = 0;
        while (inputSize < sizeof(inputBatch) && Serial.available()) inputBatch[inputSize++] = Serial.read();
        if (inputSize || millis() - lastPoll >= 20) {
            lastPoll = millis();
            queued = true;
            ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &serialEvent);
        }
    }
    delay(1);
}
