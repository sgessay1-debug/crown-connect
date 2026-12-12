/*
 * CROWN CONNECT - ESP32 firmware
 * ------------------------------------------------------------
 * 차량 리모컨 키의 [잠금]/[해제] 버튼을 릴레이로 대신 눌러주는
 * 블루투스(BLE) 장치. 아이폰 앱 CROWN CONNECT 와 짝을 이룬다.
 *
 * 동작 요약
 *  - 아이폰이 연결되면 4바이트 난수(nonce)를 보낸다.
 *  - 아이폰은 SHA-256(SECRET + nonce) 의 앞 8바이트를 되돌려
 *    보내 "내가 주인 폰"임을 증명한다(인증).
 *  - 인증된 폰만 잠금/해제 명령을 보낼 수 있다.
 *  - 인증된 폰이 멀어져 연결이 끊기면 자동으로 잠근다.
 *
 * 하드웨어
 *  - ESP32 개발보드 (차량 USB 5V 상시전원)
 *  - 2채널 릴레이 모듈
 *      D26 -> IN1 : 잠금 버튼
 *      D27 -> IN2 : 해제 버튼
 *      5V/GND -> VCC/GND
 *  - 릴레이 CH1/CH2 의 COM·NO 를 리모컨 잠금/해제 버튼 접점에 납땜
 *
 * ★ 설치 전 반드시 바꿀 것: 아래 SECRET 문자열.
 *   아이폰 앱에도 똑같은 값을 넣어야 한다.
 * ------------------------------------------------------------
 */

#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include "mbedtls/sha256.h"
#include "esp_system.h"

// ===================== 사용자 설정 =====================
// 본인만 아는 비밀 문구로 바꾸세요(아이폰 앱과 동일해야 함).
static const char* SECRET = "change-this-secret-0000";

// 릴레이 핀
static const int PIN_LOCK   = 26;   // IN1
static const int PIN_UNLOCK = 27;   // IN2

// 대부분의 저가 릴레이 모듈은 LOW 신호에서 작동(active-low).
// 만약 반대로 동작하면 false 로 바꾸세요.
static const bool RELAY_ACTIVE_LOW = true;

// 버튼을 누르고 있는 시간(ms)
static const int PULSE_MS = 400;

// 연결이 끊기면 자동으로 잠글지 여부
static const bool AUTO_LOCK_ON_DISCONNECT = true;
// ======================================================

// BLE UUID (이 프로젝트 전용 값)
#define SVC_UUID "7a9c0001-4b2a-4c3d-9e10-crown0connect"
#define RX_UUID  "7a9c0002-4b2a-4c3d-9e10-crown0connect"  // 폰 -> ESP (write)
#define TX_UUID  "7a9c0003-4b2a-4c3d-9e10-crown0connect"  // ESP -> 폰 (notify)

// 위 UUID 는 가독성을 위한 표기이며, 실제로는 128bit 형식이 필요하다.
// 아래 정식 UUID 를 사용한다(앱과 반드시 동일).
static const char* UUID_SVC = "7a9c0001-4b2a-4c3d-9e10-c0c0c0c00001";
static const char* UUID_RX  = "7a9c0001-4b2a-4c3d-9e10-c0c0c0c00002";
static const char* UUID_TX  = "7a9c0001-4b2a-4c3d-9e10-c0c0c0c00003";

BLECharacteristic* txChar = nullptr;
bool deviceConnected   = false;
bool authed            = false;
uint8_t nonce[4];

// 명령 코드
static const uint8_t CMD_AUTH   = 0x41; // 'A' + 8바이트 증명값
static const uint8_t CMD_UNLOCK = 0x01;
static const uint8_t CMD_LOCK   = 0x02;

// 상태 코드(ESP -> 폰 notify 의 첫 바이트)
static const uint8_t EVT_NONCE   = 0x4E; // 'N' + 4바이트 nonce
static const uint8_t EVT_OK      = 0x4B; // 'K' + 명령코드
static const uint8_t EVT_DENY    = 0x44; // 'D'

static void relayIdle(int pin) { digitalWrite(pin, RELAY_ACTIVE_LOW ? HIGH : LOW); }
static void relayOn(int pin)   { digitalWrite(pin, RELAY_ACTIVE_LOW ? LOW  : HIGH); }

void pulse(int pin) {
  relayOn(pin);
  delay(PULSE_MS);
  relayIdle(pin);
}

void doLock()   { pulse(PIN_LOCK); }
void doUnlock() { pulse(PIN_UNLOCK); }

void newNonce() {
  uint32_t r = esp_random();
  nonce[0] = r & 0xFF; nonce[1] = (r >> 8) & 0xFF;
  nonce[2] = (r >> 16) & 0xFF; nonce[3] = (r >> 24) & 0xFF;
}

void sendNonce() {
  if (!txChar) return;
  uint8_t pkt[5];
  pkt[0] = EVT_NONCE;
  memcpy(pkt + 1, nonce, 4);
  txChar->setValue(pkt, 5);
  txChar->notify();
}

void sendByte(uint8_t evt, uint8_t extra) {
  if (!txChar) return;
  uint8_t pkt[2] = { evt, extra };
  txChar->setValue(pkt, 2);
  txChar->notify();
}

// SECRET + nonce 의 SHA-256 앞 8바이트를 계산
void expectedProof(uint8_t out[8]) {
  uint8_t full[32];
  mbedtls_sha256_context ctx;
  mbedtls_sha256_init(&ctx);
  mbedtls_sha256_starts(&ctx, 0);
  mbedtls_sha256_update(&ctx, (const unsigned char*)SECRET, strlen(SECRET));
  mbedtls_sha256_update(&ctx, nonce, 4);
  mbedtls_sha256_finish(&ctx, full);
  mbedtls_sha256_free(&ctx);
  memcpy(out, full, 8);
}

class ServerCB : public BLEServerCallbacks {
  void onConnect(BLEServer* s) override {
    deviceConnected = true;
    authed = false;
    newNonce();
    // 연결 직후 nonce 전송은 onConnect 시점보다 약간 뒤가 안전
  }
  void onDisconnect(BLEServer* s) override {
    bool wasAuthed = authed;
    deviceConnected = false;
    authed = false;
    if (AUTO_LOCK_ON_DISCONNECT && wasAuthed) {
      doLock();  // 인증된 폰이 멀어짐 -> 자동 잠금
    }
    BLEDevice::startAdvertising();  // 다시 광고(재연결 대기)
  }
};

class RxCB : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override {
    std::string v = c->getValue();
    if (v.empty()) return;
    uint8_t cmd = (uint8_t)v[0];

    if (cmd == CMD_AUTH) {
      if (v.size() < 9) { sendByte(EVT_DENY, 0); return; }
      uint8_t want[8];
      expectedProof(want);
      bool ok = (memcmp(want, v.data() + 1, 8) == 0);
      authed = ok;
      if (ok) sendByte(EVT_OK, CMD_AUTH);
      else {
        sendByte(EVT_DENY, 0);
        newNonce();      // 실패 시 nonce 교체
        sendNonce();
      }
      return;
    }

    if (!authed) { sendByte(EVT_DENY, cmd); return; }

    if (cmd == CMD_UNLOCK)      { doUnlock(); sendByte(EVT_OK, CMD_UNLOCK); }
    else if (cmd == CMD_LOCK)   { doLock();   sendByte(EVT_OK, CMD_LOCK); }
    else                        { sendByte(EVT_DENY, cmd); }
  }
};

void setup() {
  pinMode(PIN_LOCK, OUTPUT);
  pinMode(PIN_UNLOCK, OUTPUT);
  relayIdle(PIN_LOCK);
  relayIdle(PIN_UNLOCK);

  BLEDevice::init("CROWN CONNECT");
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new ServerCB());

  BLEService* svc = server->createService(UUID_SVC);

  BLECharacteristic* rx = svc->createCharacteristic(
      UUID_RX, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
  rx->setCallbacks(new RxCB());

  txChar = svc->createCharacteristic(
      UUID_TX, BLECharacteristic::PROPERTY_NOTIFY);
  txChar->addDescriptor(new BLE2902());

  svc->start();

  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(UUID_SVC);
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();
}

unsigned long connectedAt = 0;
bool nonceSent = false;

void loop() {
  // 연결 직후 한 번만 nonce 전송
  if (deviceConnected && !nonceSent) {
    delay(300);
    sendNonce();
    nonceSent = true;
  }
  if (!deviceConnected) nonceSent = false;
  delay(50);
}
