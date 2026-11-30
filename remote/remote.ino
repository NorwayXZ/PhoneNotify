// PhoneNotify "Remote" board: one ESP32-S3 = Bluetooth keyboard + mouse for up to 5 iPhones at once.
// The Mac (PhoneNotify) talks to it over USB serial, 115200, one line per command, JSON lines back.
//
// Commands (optional "#<id> " prefix makes the board answer {"t":"ack","id":<id>,...}):
//   HELLO | LIST                      board info + every known phone
//   @<addr> <action>                  run an action on one phone (addr = phone's identity address)
//   PARK <addr> / UNPARK <addr>       keep a phone disconnected (its on-screen keyboard comes back) / allow again
//   FORGET <addr>                     drop the pairing with that phone
//   UNPAIRALL                         drop every pairing
// Actions:
//   TYPE <ascii text>   KEY <mod hex> <code hex>   ENTER TAB ESC BKSP
//   MOVE <dx> <dy>      CLICK  DOWN  UP            SCROLL <n>   CORNER
//   CONS <hex>          (consumer usage: 223 Home, CD play/pause, E9/EA volume)
//   WAIT <ms>
// Events: {"t":"hello",...} {"t":"phone","addr":..,"on":true|false,"name":..,"secure":..}
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>
#include <vector>

#define FW_VERSION 2
#define MAX_PHONES 5   // controller has 6 activity slots: 5 links + advertising

static const uint8_t reportMap[] = {
  // Keyboard, report ID 1
  0x05,0x01, 0x09,0x06, 0xA1,0x01, 0x85,0x01,
  0x05,0x07, 0x19,0xE0, 0x29,0xE7, 0x15,0x00, 0x25,0x01, 0x75,0x01, 0x95,0x08, 0x81,0x02,
  0x95,0x01, 0x75,0x08, 0x81,0x01,
  0x95,0x05, 0x75,0x01, 0x05,0x08, 0x19,0x01, 0x29,0x05, 0x91,0x02,
  0x95,0x01, 0x75,0x03, 0x91,0x01,
  0x95,0x06, 0x75,0x08, 0x15,0x00, 0x25,0x73, 0x05,0x07, 0x19,0x00, 0x29,0x73, 0x81,0x00,
  0xC0,
  // Mouse, report ID 2
  0x05,0x01, 0x09,0x02, 0xA1,0x01, 0x85,0x02, 0x09,0x01, 0xA1,0x00,
  0x05,0x09, 0x19,0x01, 0x29,0x03, 0x15,0x00, 0x25,0x01, 0x95,0x03, 0x75,0x01, 0x81,0x02,
  0x95,0x01, 0x75,0x05, 0x81,0x01,
  0x05,0x01, 0x09,0x30, 0x09,0x31, 0x09,0x38, 0x15,0x81, 0x25,0x7F, 0x75,0x08, 0x95,0x03, 0x81,0x06,
  0xC0, 0xC0,
  // Consumer control, report ID 3
  0x05,0x0C, 0x09,0x01, 0xA1,0x01, 0x85,0x03,
  0x15,0x00, 0x26,0xFF,0x03, 0x19,0x00, 0x2A,0xFF,0x03, 0x75,0x10, 0x95,0x01, 0x81,0x00,
  0xC0
};

struct Phone {
  bool used = false;
  uint16_t h = 0;
  String addr;          // identity address once bonded (stable), else the over-the-air one
  bool secure = false;
  bool wantName = false;
  String name;
  uint8_t buttons = 0;
};

static NimBLEServer* server;
static NimBLEHIDDevice* hid;
static NimBLECharacteristic *kbdIn, *mouseIn, *consIn;
static Phone phones[MAX_PHONES];
static std::vector<String> parked;
static volatile bool listDirty = false;


static String jesc(const String& s) {
  String o; o.reserve(s.length() + 4);
  for (unsigned i = 0; i < s.length(); i++) {
    char c = s[i];
    if (c == '"' || c == '\\') { o += '\\'; o += c; }
    else if ((uint8_t)c < 0x20) o += ' ';
    else o += c;
  }
  return o;
}
static bool isParked(const String& a) { for (auto& p : parked) if (p.equalsIgnoreCase(a)) return true; return false; }
static Phone* byHandle(uint16_t h) { for (auto& p : phones) if (p.used && p.h == h) return &p; return nullptr; }
static Phone* byAddr(const String& a) { for (auto& p : phones) if (p.used && p.addr.equalsIgnoreCase(a)) return &p; return nullptr; }

static void emitPhone(const Phone& p) {
  Serial.printf("{\"t\":\"phone\",\"addr\":\"%s\",\"on\":true,\"secure\":%s,\"name\":\"%s\"}\n",
                p.addr.c_str(), p.secure ? "true" : "false", jesc(p.name).c_str());
}
static void emitOff(const String& a, const char* why) {
  Serial.printf("{\"t\":\"phone\",\"addr\":\"%s\",\"on\":false,\"why\":\"%s\"}\n", a.c_str(), why);
}
static void emitHello() {
  String bonds;
  for (int i = 0; i < NimBLEDevice::getNumBonds(); i++) {
    if (i) bonds += ",";
    bonds += "\""; bonds += NimBLEDevice::getBondedAddress(i).toString().c_str(); bonds += "\"";
  }
  Serial.printf("{\"t\":\"hello\",\"role\":\"remote\",\"fw\":%d,\"max\":%d,\"mac\":\"%s\",\"links\":%d,\"bonds\":[%s]}\n",
                FW_VERSION, MAX_PHONES, NimBLEDevice::getAddress().toString().c_str(), server->getConnectedCount(), bonds.c_str());
}
static void emitList() {
  emitHello();
  for (auto& p : phones) if (p.used) emitPhone(p);
  for (int i = 0; i < NimBLEDevice::getNumBonds(); i++) {     // paired phones that are not here right now
    String a = NimBLEDevice::getBondedAddress(i).toString().c_str();
    if (!byAddr(a)) emitOff(a, isParked(a) ? "parked" : "away");
  }
  Serial.println("{\"t\":\"list_end\"}");
}

static void advertiseIfRoom() {
  if (server->getConnectedCount() < MAX_PHONES && !NimBLEDevice::getAdvertising()->isAdvertising())
    NimBLEDevice::startAdvertising();
}

// The bond store is full: NimBLE would delete the oldest phone's pairing. Say so loudly.
class DeviceCB : public NimBLEDeviceCallbacks {
  int onStoreStatus(struct ble_store_status_event* e, void* arg) override {
    Serial.printf("{\"t\":\"s\",\"s\":\"store_%s\",\"obj\":%d}\n",
                  e->event_code == BLE_STORE_EVENT_OVERFLOW ? "overflow" : "full",
                  e->event_code == BLE_STORE_EVENT_OVERFLOW ? e->overflow.obj_type : e->full.obj_type);
    return ble_store_util_status_rr(e, arg);
  }
};

class ServerCB : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* s, NimBLEConnInfo& ci) override {
    for (auto& p : phones) if (!p.used) {
      p = Phone(); p.used = true; p.h = ci.getConnHandle(); p.addr = ci.getAddress().toString().c_str();
      break;
    }
    advertiseIfRoom();
  }
  void onDisconnect(NimBLEServer* s, NimBLEConnInfo& ci, int reason) override {
    Serial.printf("{\"t\":\"disc\",\"ota\":\"%s\",\"id\":\"%s\",\"reason\":%d}\n",
                  ci.getAddress().toString().c_str(), ci.getIdAddress().toString().c_str(), reason);
    if (Phone* p = byHandle(ci.getConnHandle())) {
      String a = p->addr; bool wasSecure = p->secure; *p = Phone();
      if (wasSecure) emitOff(a, isParked(a) ? "parked" : "left");
    }
    advertiseIfRoom();
  }
  void onAuthenticationComplete(NimBLEConnInfo& ci) override {
    Phone* p = byHandle(ci.getConnHandle());
    if (!p) return;
    Serial.printf("{\"t\":\"auth\",\"ota\":\"%s\",\"id\":\"%s\",\"enc\":%d,\"bonded\":%d,\"auth\":%d,\"bonds\":%d}\n",
                  ci.getAddress().toString().c_str(), ci.getIdAddress().toString().c_str(), ci.isEncrypted(),
                  ci.isBonded(), ci.isAuthenticated(), NimBLEDevice::getNumBonds());
    p->addr = ci.getIdAddress().toString().c_str();
    if (!ci.isEncrypted()) { server->disconnect(ci.getConnHandle()); return; }
    if (isParked(p->addr)) { server->disconnect(ci.getConnHandle()); return; }
    p->secure = true; p->wantName = true; p->name = "";
    listDirty = true;

  }
};

// ---- HID reports, sent to one phone only ----
static void kbd(uint16_t h, uint8_t mod, uint8_t code) {
  uint8_t r[8] = {mod, 0, code, 0, 0, 0, 0, 0};
  kbdIn->notify(r, 8, h); delay(12);
  memset(r, 0, 8); kbdIn->notify(r, 8, h); delay(12);
}
static void mouse(Phone& p, int8_t dx, int8_t dy, int8_t wheel) {
  uint8_t r[4] = {p.buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)wheel};
  mouseIn->notify(r, 4, p.h); delay(8);
}
static void moveBy(Phone& p, long dx, long dy) {
  while (dx || dy) {
    int8_t sx = constrain(dx, -20, 20), sy = constrain(dy, -20, 20);   // small steps = less pointer acceleration
    mouse(p, sx, sy, 0); dx -= sx; dy -= sy;
  }
}
static void consumer(uint16_t h, uint16_t usage) {
  uint8_t r[2] = {(uint8_t)(usage & 0xFF), (uint8_t)(usage >> 8)};
  consIn->notify(r, 2, h); delay(30);
  r[0] = r[1] = 0; consIn->notify(r, 2, h); delay(12);
}

static bool asciiToKey(char c, uint8_t& mod, uint8_t& code) {
  mod = 0;
  if (c >= 'a' && c <= 'z') { code = 0x04 + (c - 'a'); return true; }
  if (c >= 'A' && c <= 'Z') { mod = 0x02; code = 0x04 + (c - 'A'); return true; }
  if (c >= '1' && c <= '9') { code = 0x1E + (c - '1'); return true; }
  if (c == '0') { code = 0x27; return true; }
  static const char* plain = " -=[]\\;'`,./";
  static const uint8_t plainC[] = {0x2C,0x2D,0x2E,0x2F,0x30,0x31,0x33,0x34,0x35,0x36,0x37,0x38};
  static const char* shift = "!@#$%^&*()_+{}|:\"~<>?";
  static const uint8_t shiftC[] = {0x1E,0x1F,0x20,0x21,0x22,0x23,0x24,0x25,0x26,0x27,0x2D,0x2E,0x2F,0x30,0x31,0x33,0x34,0x35,0x36,0x37,0x38};
  for (int i = 0; plain[i]; i++) if (plain[i] == c) { code = plainC[i]; return true; }
  for (int i = 0; shift[i]; i++) if (shift[i] == c) { mod = 0x02; code = shiftC[i]; return true; }
  return false;
}

// returns "" on success, else an error word
static String runAction(Phone& p, String cmd, String arg) {
  cmd.toUpperCase();
  if (cmd == "TYPE") {
    for (unsigned i = 0; i < arg.length(); i++) { uint8_t m, k; if (asciiToKey(arg[i], m, k)) kbd(p.h, m, k); else return "non_ascii"; }
  } else if (cmd == "KEY") {
    int s = arg.indexOf(' '); if (s < 0) return "bad_args";
    kbd(p.h, strtol(arg.substring(0, s).c_str(), 0, 16), strtol(arg.substring(s + 1).c_str(), 0, 16));
  } else if (cmd == "ENTER") kbd(p.h, 0, 0x28);
  else if (cmd == "TAB") kbd(p.h, 0, 0x2B);
  else if (cmd == "ESC") kbd(p.h, 0, 0x29);
  else if (cmd == "BKSP") kbd(p.h, 0, 0x2A);
  else if (cmd == "MOVE") { int s = arg.indexOf(' '); if (s < 0) return "bad_args"; moveBy(p, arg.substring(0, s).toInt(), arg.substring(s + 1).toInt()); }
  else if (cmd == "CLICK") { p.buttons = 1; mouse(p, 0, 0, 0); delay(40); p.buttons = 0; mouse(p, 0, 0, 0); }
  else if (cmd == "DOWN") { p.buttons = 1; mouse(p, 0, 0, 0); }
  else if (cmd == "UP") { p.buttons = 0; mouse(p, 0, 0, 0); }
  else if (cmd == "SCROLL") { long n = arg.toInt(); while (n) { int8_t s = constrain(n, -5, 5); mouse(p, 0, 0, s); n -= s; } }
  else if (cmd == "CORNER") moveBy(p, -3000, -6000);
  else if (cmd == "CONS") consumer(p.h, strtol(arg.c_str(), 0, 16));
  else if (cmd == "WAIT") delay(constrain(arg.toInt(), 0, 10000));
  else return "unknown";
  return "";
}

static void ack(long id, const String& err) {
  if (id < 0) return;
  if (err.length()) Serial.printf("{\"t\":\"ack\",\"id\":%ld,\"ok\":false,\"err\":\"%s\"}\n", id, err.c_str());
  else Serial.printf("{\"t\":\"ack\",\"id\":%ld,\"ok\":true}\n", id);
}

static void handle(String line) {
  line.trim();
  if (!line.length()) return;
  long id = -1;
  if (line[0] == '#') { int s = line.indexOf(' '); id = line.substring(1, s < 0 ? line.length() : s).toInt(); line = s < 0 ? "" : line.substring(s + 1); line.trim(); }
  int sp = line.indexOf(' ');
  String head = sp < 0 ? line : line.substring(0, sp), rest = sp < 0 ? "" : line.substring(sp + 1);
  String up = head; up.toUpperCase();
  if (up == "HELLO" || up == "PING") { emitHello(); ack(id, ""); return; }
  if (up == "LIST") { emitList(); ack(id, ""); return; }
  if (up == "PARK") {
    if (!isParked(rest)) parked.push_back(rest);
    if (Phone* p = byAddr(rest)) server->disconnect(p->h);
    ack(id, ""); return;
  }
  if (up == "UNPARK") {
    for (size_t i = 0; i < parked.size(); i++) if (parked[i].equalsIgnoreCase(rest)) { parked.erase(parked.begin() + i); break; }
    ack(id, ""); return;
  }
  if (up == "UNPAIRALL") {
    for (auto& p : phones) if (p.used) server->disconnect(p.h);
    NimBLEDevice::deleteAllBonds();
    ack(id, ""); return;
  }
  if (up == "FORGET") {
    if (Phone* p = byAddr(rest)) server->disconnect(p->h);
    NimBLEAddress a(std::string(rest.c_str()), BLE_ADDR_PUBLIC);
    bool ok = NimBLEDevice::deleteBond(a) || NimBLEDevice::deleteBond(NimBLEAddress(std::string(rest.c_str()), BLE_ADDR_RANDOM));
    ack(id, ok ? "" : "not_bonded"); return;
  }
  if (head.startsWith("@")) {
    Phone* p = byAddr(head.substring(1));
    if (!p || !p->secure) { ack(id, "phone_offline"); return; }
    int s2 = rest.indexOf(' ');
    String cmd = s2 < 0 ? rest : rest.substring(0, s2), arg = s2 < 0 ? "" : rest.substring(s2 + 1);
    ack(id, runAction(*p, cmd, arg)); return;
  }
  ack(id, "unknown");
}

static void readNames() {
  for (auto& p : phones) {
    if (!p.used || !p.wantName) continue;
    p.wantName = false;
    if (NimBLEClient* c = server->getClient(p.h)) {
      if (NimBLERemoteService* gap = c->getService(NimBLEUUID((uint16_t)0x1800)))
        if (NimBLERemoteCharacteristic* dn = gap->getCharacteristic(NimBLEUUID((uint16_t)0x2A00)))
          p.name = dn->readValue().c_str();
    }
    if (!p.name.length()) p.name = "iPhone";
    if (p.used) emitPhone(p);
  }
}

void setup() {
  Serial.begin(115200);
  NimBLEDevice::init("ESP32 Remote");
  NimBLEDevice::setDeviceCallbacks(new DeviceCB());
  NimBLEDevice::setPower(9);
  NimBLEDevice::setSecurityAuth(true, false, true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
  server = NimBLEDevice::createServer();
  server->setCallbacks(new ServerCB());
  server->advertiseOnDisconnect(false);                  // advertiseIfRoom() decides
  hid = new NimBLEHIDDevice(server);
  hid->setManufacturer("Espressif");
  hid->setPnp(0x02, 0x303A, 0x8001, 0x0200);
  hid->setHidInfo(0x00, 0x01);
  hid->setReportMap((uint8_t*)reportMap, sizeof(reportMap));
  kbdIn = hid->getInputReport(1);
  hid->getOutputReport(1);
  mouseIn = hid->getInputReport(2);
  consIn = hid->getInputReport(3);
  hid->setBatteryLevel(100);
  server->start();
  NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
  adv->setAppearance(0x03C0);
  adv->addServiceUUID(hid->getHidService()->getUUID());
  adv->setName("ESP32 Remote");
  adv->enableScanResponse(true);
  adv->start();
  emitHello();
}

void loop() {
  static String buf;
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\n') { handle(buf); buf = ""; } else if (c != '\r') buf += c;
  }
  if (listDirty) { listDirty = false; readNames(); }
  static uint32_t lastAdv = 0;
  if (millis() - lastAdv > 3000) { lastAdv = millis(); advertiseIfRoom(); }
  delay(2);
}
