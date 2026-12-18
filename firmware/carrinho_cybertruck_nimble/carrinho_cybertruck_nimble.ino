#include <NimBLEDevice.h>
#include <ESP32Servo.h>
#include <Preferences.h>
#include <Update.h>

// --- PINAGEM ESP32-C3 SUPER MINI ---
const int PIN_BAT_ADC     = 0;  // Divisor de tensão (100k + 100k ou 47k + 47k)

const int PIN_TRACAO_A    = 1;  // L9110S A-1A (Motor Tração)
const int PIN_TRACAO_B    = 2;  // L9110S A-1B (Motor Tração)
const int PIN_SERVO       = 3;  // Sinal do Servomotor de Direção

const int PIN_FAROL_BAIXO = 5;  // Farol Baixo (100% digital)
const int PIN_SETA_ESQ    = 6;  // LEDs Seta Esquerda (pisca também no alerta)
const int PIN_SETA_DIR    = 7;  // LEDs Seta Direita (pisca também no alerta)
const int PIN_RE          = 8;  // LEDs Luz de Ré (Branco)
const int PIN_FREIO       = 10; // LEDs Luz de Freio / Lanterna (Vermelho - PWM)
const int PIN_FAROL_ALTO  = 20; // Farol Alto via transistor BC337 (ajuste se usou outro pino)

// --- CALIBRAÇÃO BATERIA 1S (Resistores iguais = fator 2.0) ---
const float FATOR_DIVISOR = 2.0;
const float VBAT_MIN = 3.30; // 0%
const float VBAT_MAX = 4.20; // 100%

// --- CALIBRAÇÃO DINÂMICA DO SERVO (AJUSTÁVEL PELO APP E SALVA NA FLASH) ---
int servoCentro    = 90;   // 50..130
int servoCursoEsq  = 35;   // 10..65 graus a partir do centro
int servoCursoDir  = 35;   // 10..65 graus a partir do centro
bool servoInverter = true; // Padrão true (invertido)

// --- PARÂMETROS PWM E SEGURANÇA ---
const int PWM_FREQ = 1000;
const int PWM_RES  = 8; // 0..255
const unsigned long FAILSAFE_MS = 500;
const unsigned long BLINK_MS    = 400;

// --- UUIDs NORDIC UART (CONTROLE & TELEMETRIA) ---
#define SERVICE_UUID "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHAR_RX_UUID "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHAR_TX_UUID "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

// --- UUIDs SERVIÇO BLE OTA ---
#define OTA_SERVICE_UUID   "FB1E4001-54AE-4A28-9F74-DFCCB248601D"
#define OTA_CTRL_CHAR_UUID "FB1E4002-54AE-4A28-9F74-DFCCB248601D"
#define OTA_DATA_CHAR_UUID "FB1E4003-54AE-4A28-9F74-DFCCB248601D"

Servo servoDirecao;
Preferences prefs;
int ultimoAnguloServo = -1;

NimBLEServer* pServer = nullptr;
NimBLECharacteristic* pTxChar = nullptr;
NimBLECharacteristic* pOtaCtrlChar = nullptr;

volatile bool deviceConnected = false;
bool oldDeviceConnected = false;

// Estado OTA
volatile bool otaInProgress = false;
volatile bool otaRebootPending = false;
unsigned long otaRebootAt = 0;
size_t otaTotalSize = 0;
size_t otaReceivedSize = 0;

// Bitmask das flags recebidas do app:
// 1 = Seta Esq | 2 = Seta Dir | 4 = Farol Baixo | 8 = Farol Alto
// 16 = Pisca-Alerta | 32 = Freio Mão | 64 = Marcha Ré (R)
int cmdThrottle = 0;
int cmdSteer    = 0;
int cmdMode     = 1;
int cmdFlags    = 32;

float vBatFiltrada = 4.0;
unsigned long lastCmdTime = 0;
unsigned long lastBlinkTime = 0;
unsigned long lastTelemetryTime = 0;
bool blinkState = false;

char rxBuf[48];
volatile bool hasNewPacket = false;

void carregarConfigServo() {
  prefs.begin("cybertruck", true);
  servoCentro   = constrain(prefs.getInt("centro", 90), 50, 130);
  servoCursoEsq = constrain(prefs.getInt("esq", 35), 10, 65);
  servoCursoDir = constrain(prefs.getInt("dir", 35), 10, 65);
  servoInverter = prefs.getBool("inv", true);
  prefs.end();
}

void salvarConfigServo() {
  prefs.begin("cybertruck", false);
  prefs.putInt("centro", servoCentro);
  prefs.putInt("esq", servoCursoEsq);
  prefs.putInt("dir", servoCursoDir);
  prefs.putBool("inv", servoInverter);
  prefs.end();
  Serial.printf("Servo salvo na flash: C=%d E=%d D=%d Inv=%d\n",
                servoCentro, servoCursoEsq, servoCursoDir, servoInverter ? 1 : 0);
}

void configurarPwmPino(int pin, int channel) {
#if ESP_ARDUINO_VERSION_MAJOR >= 3
  ledcAttach(pin, PWM_FREQ, PWM_RES);
#else
  ledcSetup(channel, PWM_FREQ, PWM_RES);
  ledcAttachPin(pin, channel);
#endif
}

void escreverPwm(int pin, int channel, uint8_t duty) {
#if ESP_ARDUINO_VERSION_MAJOR >= 3
  ledcWrite(pin, duty);
#else
  ledcWrite(channel, duty);
#endif
}

void centralizarServo() {
  if (servoDirecao.attached() && ultimoAnguloServo != servoCentro) {
    servoDirecao.write(servoCentro);
    ultimoAnguloServo = servoCentro;
  }
}

void pararMotores() {
  escreverPwm(PIN_TRACAO_A, 2, 0);
  escreverPwm(PIN_TRACAO_B, 3, 0);
  centralizarServo();
}

void notificarOtaStatus(const char* msg) {
  if (pOtaCtrlChar != nullptr && deviceConnected) {
    pOtaCtrlChar->setValue((uint8_t*)msg, strlen(msg));
    pOtaCtrlChar->notify();
  }
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* server, NimBLEConnInfo& connInfo) override {
    deviceConnected = true;
    Serial.println("App conectado via NimBLE!");
  }
  void onDisconnect(NimBLEServer* server, NimBLEConnInfo& connInfo, int reason) override {
    deviceConnected = false;
    cmdThrottle = 0;
    cmdSteer = 0;
    pararMotores();
    if (otaInProgress) {
      Update.abort();
      otaInProgress = false;
      Serial.println("OTA abortado por desconexao.");
    }
    Serial.println("App desconectado - failsafe acionado.");
  }
};

class RxCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* pCharacteristic, NimBLEConnInfo& connInfo) override {
    if (otaInProgress) return;
    if (!hasNewPacket) {
      std::string val = pCharacteristic->getValue();
      if (!val.empty()) {
        size_t len = val.length();
        if (len >= sizeof(rxBuf)) len = sizeof(rxBuf) - 1;
        memcpy(rxBuf, val.data(), len);
        rxBuf[len] = '\0';
        hasNewPacket = true;
      }
    }
  }
};

class OtaCtrlCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* pCharacteristic, NimBLEConnInfo& connInfo) override {
    std::string raw = pCharacteristic->getValue();
    String cmd = String(raw.c_str());
    cmd.trim();

    if (cmd.startsWith("BEGIN:")) {
      pararMotores();
      cmdThrottle = 0;
      cmdSteer = 0;
      digitalWrite(PIN_SETA_ESQ, HIGH);
      digitalWrite(PIN_SETA_DIR, HIGH);

      otaTotalSize = (size_t)cmd.substring(6).toInt();
      otaReceivedSize = 0;

      if (otaTotalSize == 0 || !Update.begin(otaTotalSize)) {
        otaInProgress = false;
        Serial.printf("Falha Update.begin(%u): %s\n", (unsigned)otaTotalSize, Update.errorString());
        notificarOtaStatus("ERR:BEGIN");
        return;
      }
      otaInProgress = true;
      Serial.printf("NimBLE OTA iniciado (%u bytes)\n", (unsigned)otaTotalSize);
      notificarOtaStatus("READY");

    } else if (cmd == "END") {
      if (!otaInProgress) return;
      if (Update.end(true)) {
        otaInProgress = false;
        Serial.println("NimBLE OTA concluido! Reiniciando...");
        notificarOtaStatus("OK");
        otaRebootPending = true;
        otaRebootAt = millis() + 600;
      } else {
        otaInProgress = false;
        Serial.printf("Erro Update.end: %s\n", Update.errorString());
        notificarOtaStatus("ERR:END");
      }

    } else if (cmd == "ABORT") {
      if (otaInProgress) {
        Update.abort();
        otaInProgress = false;
      }
      digitalWrite(PIN_SETA_ESQ, LOW);
      digitalWrite(PIN_SETA_DIR, LOW);
      notificarOtaStatus("ABORTED");
    }
  }
};

class OtaDataCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* pCharacteristic, NimBLEConnInfo& connInfo) override {
    if (!otaInProgress) return;
    std::string chunk = pCharacteristic->getValue();
    size_t len = chunk.length();
    if (len == 0) return;

    size_t written = Update.write((uint8_t*)chunk.data(), len);
    if (written != len) {
      otaInProgress = false;
      Update.abort();
      Serial.printf("Erro escrita flash (%u/%u)\n", (unsigned)written, (unsigned)len);
      notificarOtaStatus("ERR:WRITE");
      return;
    }
    otaReceivedSize += written;
  }
};

void atualizarDirecaoServo() {
  int steer = cmdSteer;
  if (abs(steer) < 6) steer = 0; // Zona morta no centro

  int dirSign = servoInverter ? -1 : 1;
  int targetEsq = constrain(servoCentro - (dirSign * servoCursoEsq), 10, 170);
  int targetDir = constrain(servoCentro + (dirSign * servoCursoDir), 10, 170);

  int angulo = servoCentro;
  if (steer < 0) {
    angulo = map(steer, -100, 0, targetEsq, servoCentro);
  } else if (steer > 0) {
    angulo = map(steer, 0, 100, servoCentro, targetDir);
  }

  angulo = constrain(angulo, 10, 170);

  if (angulo != ultimoAnguloServo) {
    servoDirecao.write(angulo);
    ultimoAnguloServo = angulo;
  }
}

void processarPacote(const char* pkt) {
  int t = 0, s = 0, m = 1, f = 0;
  if (sscanf(pkt, "C:%d,%d,%d,%d", &t, &s, &m, &f) == 4) {
    cmdThrottle = constrain(t, -100, 100);
    cmdSteer    = constrain(s, -100, 100);
    cmdMode     = constrain(m, 0, 2);
    cmdFlags    = f;
    lastCmdTime = millis();
    return;
  }

  // Pacote de calibração do servo vindo do app: T:centro,cursoEsq,cursoDir,inv,save
  int c = 90, e = 35, d = 35, inv = 1, save = 0;
  if (sscanf(pkt, "T:%d,%d,%d,%d,%d", &c, &e, &d, &inv, &save) == 5) {
    servoCentro   = constrain(c, 50, 130);
    servoCursoEsq = constrain(e, 10, 65);
    servoCursoDir = constrain(d, 10, 65);
    servoInverter = (inv != 0);
    if (save == 1) {
      salvarConfigServo();
    }
    ultimoAnguloServo = -1; // Força aplicar o novo ângulo imediatamente
    lastCmdTime = millis();
    atualizarDirecaoServo();
  }
}

void atualizarAtuadores() {
  if (otaInProgress) {
    pararMotores();
    return;
  }

  unsigned long now = millis();
  bool handbrakeOn = (cmdFlags & 32) != 0;
  bool reverseGear = (cmdFlags & 64) != 0;
  bool farolAlto   = (cmdFlags & 8) != 0;
  bool farolBaixo  = (cmdFlags & 4) != 0 || farolAlto;
  bool headlightOn = farolBaixo || farolAlto;

  // 1. Tração (Motor A da L9110S)
  if (handbrakeOn || abs(cmdThrottle) < 5) {
    escreverPwm(PIN_TRACAO_A, 2, 0);
    escreverPwm(PIN_TRACAO_B, 3, 0);
  } else {
    uint8_t duty = map(abs(cmdThrottle), 5, 100, 110, 255);
    if (cmdThrottle > 0) {
      escreverPwm(PIN_TRACAO_A, 2, duty);
      escreverPwm(PIN_TRACAO_B, 3, 0);
    } else {
      escreverPwm(PIN_TRACAO_A, 2, 0);
      escreverPwm(PIN_TRACAO_B, 3, duty);
    }
  }

  // 2. Direção Proporcional Real (Servomotor no GPIO 3)
  atualizarDirecaoServo();

  // 3. Farol Baixo (GPIO 5) e Farol Alto (GPIO 20) em 100%
  digitalWrite(PIN_FAROL_BAIXO, farolBaixo ? HIGH : LOW);
  digitalWrite(PIN_FAROL_ALTO,  farolAlto  ? HIGH : LOW);

  // 4. Setas e Pisca-Alerta
  bool leftReq  = (cmdFlags & 1) || (cmdFlags & 16);
  bool rightReq = (cmdFlags & 2) || (cmdFlags & 16);

  if (leftReq || rightReq) {
    if (now - lastBlinkTime >= BLINK_MS) {
      lastBlinkTime = now;
      blinkState = !blinkState;
    }
    digitalWrite(PIN_SETA_ESQ, (leftReq && blinkState) ? HIGH : LOW);
    digitalWrite(PIN_SETA_DIR, (rightReq && blinkState) ? HIGH : LOW);
  } else {
    blinkState = false;
    digitalWrite(PIN_SETA_ESQ, LOW);
    digitalWrite(PIN_SETA_DIR, LOW);
  }

  // 5. Luz de Ré
  digitalWrite(PIN_RE, reverseGear ? HIGH : LOW);

  // 6. Luz de Freio e Lanterna
  bool braking = handbrakeOn || (abs(cmdThrottle) < 5);
  if (braking) {
    escreverPwm(PIN_FREIO, 4, 255);
  } else if (headlightOn) {
    escreverPwm(PIN_FREIO, 4, 45);
  } else {
    escreverPwm(PIN_FREIO, 4, 0);
  }
}

float lerTensaoBateria() {
  long somaMv = 0;
  for (int i = 0; i < 8; i++) {
    somaMv += analogReadMilliVolts(PIN_BAT_ADC);
  }
  float vPino = (somaMv / 8.0) / 1000.0;
  float vReal = vPino * FATOR_DIVISOR;

  vBatFiltrada = (vBatFiltrada * 0.85) + (vReal * 0.15);
  return vBatFiltrada;
}

void enviarTelemetria() {
  if (!deviceConnected || pTxChar == nullptr || otaInProgress) return;
  if (millis() - lastTelemetryTime < 250) return;
  lastTelemetryTime = millis();

  float vBat = lerTensaoBateria();
  int batPct = (int)(((vBat - VBAT_MIN) / (VBAT_MAX - VBAT_MIN)) * 100.0);
  batPct = constrain(batPct, 0, 100);

  bool handbrakeOn = (cmdFlags & 32) != 0;
  int speedEst = handbrakeOn ? 0 : map(abs(cmdThrottle), 0, 100, 0, 120);
  float rpmEst = handbrakeOn ? 0.0 : (abs(cmdThrottle) * 8.0 / 100.0);

  char out[48];
  snprintf(out, sizeof(out), "S:%d,%.1f,%.1f,%d,%d\n",
           speedEst, rpmEst, vBat, batPct, cmdFlags);
  pTxChar->setValue((uint8_t*)out, strlen(out));
  pTxChar->notify();
}

void setup() {
  Serial.begin(115200);
  analogReadResolution(12);

  carregarConfigServo();

  // Reserva o Timer 0 para 50 Hz do Servo antes dos canais de 1 kHz
  ESP32PWM::allocateTimer(0);
  servoDirecao.setPeriodHertz(50);
  servoDirecao.attach(PIN_SERVO, 500, 2400);
  servoDirecao.write(servoCentro);
  ultimoAnguloServo = servoCentro;

  // Canais 2, 3 e 4 para tração e luz de freio em 1 kHz
  configurarPwmPino(PIN_TRACAO_A, 2);
  configurarPwmPino(PIN_TRACAO_B, 3);
  configurarPwmPino(PIN_FREIO, 4);

  pinMode(PIN_FAROL_BAIXO, OUTPUT);
  pinMode(PIN_FAROL_ALTO, OUTPUT);
  pinMode(PIN_SETA_ESQ, OUTPUT);
  pinMode(PIN_SETA_DIR, OUTPUT);
  pinMode(PIN_RE, OUTPUT);

  pararMotores();
  digitalWrite(PIN_FAROL_BAIXO, LOW);
  digitalWrite(PIN_FAROL_ALTO, LOW);
  escreverPwm(PIN_FREIO, 4, 255);
  digitalWrite(PIN_SETA_ESQ, LOW);
  digitalWrite(PIN_SETA_DIR, LOW);
  digitalWrite(PIN_RE, LOW);

  NimBLEDevice::init("Carrinho-BLE");
  NimBLEDevice::setMTU(517);

  pServer = NimBLEDevice::createServer();
  pServer->setCallbacks(new ServerCallbacks());

  NimBLEService* pService = pServer->createService(SERVICE_UUID);

  pTxChar = pService->createCharacteristic(
    CHAR_TX_UUID,
    NIMBLE_PROPERTY::NOTIFY
  );

  NimBLECharacteristic* pRxChar = pService->createCharacteristic(
    CHAR_RX_UUID,
    NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR
  );
  pRxChar->setCallbacks(new RxCallbacks());

  pService->start();

  NimBLEService* pOtaService = pServer->createService(OTA_SERVICE_UUID);

  pOtaCtrlChar = pOtaService->createCharacteristic(
    OTA_CTRL_CHAR_UUID,
    NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::NOTIFY
  );
  pOtaCtrlChar->setCallbacks(new OtaCtrlCallbacks());

  NimBLECharacteristic* pOtaDataChar = pOtaService->createCharacteristic(
    OTA_DATA_CHAR_UUID,
    NIMBLE_PROPERTY::WRITE
  );
  pOtaDataChar->setCallbacks(new OtaDataCallbacks());

  pOtaService->start();

  NimBLEAdvertising* pAdv = NimBLEDevice::getAdvertising();
  pAdv->setName("Carrinho-BLE");
  pAdv->addServiceUUID(SERVICE_UUID);
  pAdv->addServiceUUID(OTA_SERVICE_UUID);
  pAdv->start();

  Serial.println("Cybertruck NimBLE 1S + Servo Calibravel (NVS) + OTA pronto!");
}

void loop() {
  if (otaRebootPending && millis() >= otaRebootAt) {
    ESP.restart();
  }

  if (!otaInProgress) {
    if (hasNewPacket) {
      char localBuf[48];
      strncpy(localBuf, rxBuf, sizeof(localBuf));
      hasNewPacket = false;
      processarPacote(localBuf);
    }

    if (deviceConnected && (millis() - lastCmdTime > FAILSAFE_MS)) {
      cmdThrottle = 0;
      cmdSteer = 0;
    }

    atualizarAtuadores();
    enviarTelemetria();
  }

  if (!deviceConnected && oldDeviceConnected) {
    delay(200);
    NimBLEDevice::startAdvertising();
    oldDeviceConnected = deviceConnected;
  }
  if (deviceConnected && !oldDeviceConnected) {
    oldDeviceConnected = deviceConnected;
    lastCmdTime = millis();
  }
}
