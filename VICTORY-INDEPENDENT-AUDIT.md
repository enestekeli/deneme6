# VIctory — Bağımsız Teknik Denetim

| | |
|---|---|
| Denetlenen kod | `fix/runtime-recovery-launcher`, HEAD `8b7e00f1` (denetim sırasında `15a5dc4c` → `8b7e00f1` ilerledi), `main`'in 103 commit önünde |
| Denetlenen kurulum | `C:\Users\Tekeli\Desktop\VIctory-Test` (exe, `victory.ini`, `VIctory.ps1`, `logs\` altındaki 11 frame CSV, 14 run log, 5 meta/3 crash JSON, 1 monitor CSV, ekran görüntüleri) |
| Donanım | Ryzen 5 5600 (6C/12T), RX 7700 XT 12 GB (RDNA3), 16 GB DDR4-3200, NVMe, Windows 11 (26300), 1920x1080, konsol profili Series S |
| Yöntem | Kaynak kodun fonksiyon düzeyinde okunması; logların, CSV'lerin ve sayaçların sayısal analizi; commit diff'leri ile önceki/sonraki koşuların karşılaştırılması; erişilebilir referans repoların PR/diff incelemesi |
| Yapılmayanlar | Kaynak kod değiştirilmedi, derleme/oyun/warm çalıştırılmadı, cache ve save dosyalarına dokunulmadı. Yeni ölçüm alınmadı: tüm sayılar mevcut loglardan. Hiçbir FPS kazancı ölçülmüş gibi sunulmamıştır. |

Bulgu sınıfları:
- **DOĞRULANMIŞ**: kod + log/sayaç ile kanıtlanmış.
- **GÜÇLÜ HİPOTEZ**: kod yolu doğrulanmış, etkisi veya nedenselliği tam ölçülmemiş.
- **DOĞRULANMAMIŞ İHTİMAL**: makul ama kanıtı yetersiz.

Satır numaraları HEAD `8b7e00f1` içindir. Referans repolara ait anahtar adları, bu depoda okunmadıkları için önek olmadan yazılmıştır (`xtask` `documented_switches_are_read`). Kritik bulguların bir kısmı (V-01, V-02, V-05, V-07, V-08, V-10) denetimi yürüten tarafından ayrıca koda ve loglara bakılarak çapraz doğrulanmıştır.

---

## 1. Yönetici özeti — sorulara doğrudan cevaplar

**Gözden kaçırılan en büyük problemler**
1. **Ölçümler bugüne kadar hiçbir şeyi kanıtlamıyor.** 5 benchmark koşusunun 5'i farklı bir exe ile alınmış. Aynı binary üzerinde tek bir A/B yok. En kötü sonuçlar (2,6 ve 4,2 FPS) tanılama (`diag` profili, LTO yok, 16 codegen unit) build'i ile alınmış. Yani "son 103 commit ne kazandırdı/kaybettirdi" sorusunun cevabı bugün bilinmiyor (bkz. §2).
2. **Motor kendi bellek-baskısı sezgileriyle bir geri besleme döngüsüne giriyor.** `other_memory_pressure` (commit `4a622a1f`, yalnız bu dalda) acil durum temizliğini, temizliğin hiç değiştiremeyeceği sayılara (VRAM'in WDDM commit yükü, fiziksel RAM) bağlıyor ve "boşuna temizlik" geri çekilmesini atlıyor. Sonuç: ~260 ms'de bir temizlik, her seferinde ~2 MB kazanç, 5 dakikada 19.534 komut listesinin yeniden kurulması. Commit payı düştükçe FPS çöküyor (9,4 GB → 11,4 FPS; 0,2 GB → 2,6 FPS).
3. **Darboğaz GPU değil, tek bir CPU iş parçacığı.** Her gönderimi tek `victory-submit` thread'i bir kilit altında hazırlıyor: karede 56 ms meşgul, bunun 48 ms'si hazırlık. CPU, GPU'yu karede yalnız 0,2–3,5 ms bekliyor; GPU ise karede ~46 ms CPU'yu bekliyor.
4. **Bu daldaki bir regresyon tüm GPU geri okumalarını bozuyor.** `defc1a28`, D3D12 `SubresourceIndex` alanını 64 bit offset olarak okuyup üst 4 bayttaki çöp yüzünden reddediyor. Commit'ten önce 16–18 geri okuma başarılı, sonra 0. Oyunun kare başı pozlama/parlaklık ölçümü CPU'ya hiç ulaşmıyor; 4096'ya kadar texture kopyası düşüyor.
5. **Işıklandırmanın kök nedeni ışın izleme yapısının (BVH) hiç kurulmaması.** Builder kapalı: 912.500 dispatch atıldı. `VICTORY_AMBIENT*` ayarları bunu çözmüyor, üstünü örtüyor.
6. **Texture kabul politikası kendisiyle çelişiyor.** Kabul eşiği (bütçenin %75'i ≈ 7,9 GB) mevcut kullanımın (9,3 GB) altında, tutma eşiği (%60) kabul eşiğinin de altında. Sonuç: kalıcı ret ve kalıcı tahliye (2,98 milyon ret). Mip'i düşürülen 28.262 texture'dan yalnız 21'i geri yükseltilmiş.

**Mevcut mimaride kökten yanlış olan bir yaklaşım var mı?** Evet, üç tane:
- (a) **Başlık (oyun) belleğinin kopyalanma biçimi yanlış.** Ayrık GPU'da kopyalamanın kendisi doğru. Yanlış olan, bu kopyaların sayfa başına tek ayna yerine buffer/pencere başına tutulması: aynı baytlar birden çok pencerede, büyük buffer'ların tam boy CPU aynası ve sistem RAM'inde paylaşımlı kopyalar. Bkz. V-08, H-02, H-03.
- (b) **Tüm gönderim hazırlığı tek thread'de, tek kilit altında.** 6 çekirdekli bir CPU'da bile ölçeklenmiyor. Bkz. V-05.
- (c) **Ayar ve doğrulama yöntemi.** 107 ortam değişkeniyle sezgisel ayar yapılıyor. Baskı sezgileri motorun etkileyemeyeceği sistem sayılarına bakıyor. Değişiklikler ölçülmeden birikiyor. Bkz. V-02, P-01.

**GPU neden yeterince kullanılamıyor?** GPU'yu besleyen kritik yol CPU'da:
- tek thread'de gönderim hazırlığı (V-05);
- Present'te kilit adımı, yani `SUBMIT_FRAMES=1` (H-05);
- GPU sırasının zaten garanti ettiği çit beklemelerinin CPU üzerinden yapılması (H-04);
- liste çevirisinin pahalı ve satır içi texture geçişi (V-11, V-12);
- baskı altında bilerek kısılan kayıt eşzamanlılığı (V-07, V-03).

Ayrıca GPU çalışırken sistem RAM'indeki 3,3–5,1 GB "paylaşımlı" kopyaları PCIe üzerinden okuyor (H-03). Görev Yöneticisi'ndeki GPU yüzdesine güvenilmemeli: `VICTORY_CARD_AWAKE=1` compute kuyruğunda boş döngü çalıştırıyor ve yüzdeyi şişiriyor.

**RAM neden bu kadar hızlı doluyor?** Süreç 19,5–20,7 GB private commit'e ulaşıyor. Bunun yalnız 2,3–5,9 GB'ı bellekte duruyor. Bileşenler (§5, tablo):
- VRAM'in WDDM commit yükü (~8,5–9,3 GB; RAM'de değil, ama commit sınırını tüketiyor);
- sistem RAM'ine sabitlenmiş 3,3–5,1 GB paylaşımlı GPU belleği (çoğu pencere kopyası, bunun 1,25 GB'ı çakışan pencerelerin tekrarı);
- 788 MB kilitli port bölgeleri;
- 2,67 GB başlık private belleği;
- ~1,9 GB motorun kendi heap'i (≤1 GB tam boy CPU aynaları dahil);
- dokunuldukça RAM'e gelen 4,68 GB dosya destekli fiziksel sayfa.

Boş fiziksel RAM tüm koşu boyunca 76–1.900 MB. Karede 4.000–153.000 sayfa hatası var ve kopyalama süresiyle korelasyonu r = 0,77.

**Görüntü bozukluklarının olası gerçek kaynakları** (ekran görüntüsü eşlemesi: §6.4):
- BVH builder'ın kapalı olması ve ambient yamasının kendi artefaktları (V-14, H-07);
- `defc1a28` yüzünden kırılan pozlama geri okumaları ve düşen kopyalar (V-01);
- texture kabul/tahliye politikası, başka nesnenin texture'ını göstermeye devam eden slotlar ve siyah (null) yer tutucular (V-09, V-10, V-15, V-16);
- 16 bayta hizalanmamış ham buffer görünümlerinin hep sıfır okuması (V-13);
- yakalanamayan descriptor yazımları (V-17);
- derinlik ikizinin güncellenmemesi (H-08);
- fiziksel sayfa takma adlarında bayat texture'lar (V-18);
- `ClearUnorderedAccessViewUint`'in no-op olması: oyunun FSR arka ucunun UAV temizlikleri yapılmıyor (S-01);
- shader döngü sınırları: pixel'de 128 turda piksel atılıyor (S-02);
- compute'ta örtük LOD'un hep mip 0 okuması (S-03);
- daha küçük derinlik hedefi yüzünden atlanan 310 çizim (S-09).
- Çeviri kapsamı sorun değil: 25.709 shader'dan yalnız 195'i (tessellation/geometry konteynerleri) çevrilmiyor ve hiçbiri çalışma sırasında kullanılmıyor (§6.3).

**Faydasız veya zararlı olabilecek önceki yamalar:**
- `defc1a28` zararlı (doğrulanmış);
- `4a622a1f` zararlı (güçlü);
- `ccf66aa1` zararlı (doğrulanmış duraksama);
- `da5c92a4` yüz invariantı için riskli;
- `VICTORY_AMBIENT*` maskeleme yapıyor;
- `KEEP_SHOWN=2` yanlış texture gösteriyor;
- `TEXTURE_MAX=1024` her kalite modunda gizli kalite düşürüyor;
- RDNA4 için konmuş `SKIP_PIPELINES` RDNA3'te saç gölgesi geçişini düşürüyor;
- `PORT_ALL=1` varsayılanı bu makinede ölçülmemiş.

Tam liste: §7.

**Hangi referans repo geliştirmeleri Windows'a uyarlanabilir?**
- xmem #93'ün 11 → 36 FPS'i bizim build'e **taşınmaz**. xmem'in Linux'taki kendi bellek modelinin (yamalı RADV ile başlık sayfalarını VRAM'e taşıma) yarattığı bir patolojiyi düzeltiyor. Ayrıca "önce" koşusu da swap kullanıyordu.
- #81 ve #98 zaten dalda. #51'in karşılığı var. #100'ün amacı Windows'ta foxhound'un kütüphane kaydını kısıtlaması olarak uyarlanabilir.
- Uyarlanabilir en değerli adaylar foxhound'da. VIctory-NVIDIA ve ScarlettPort DMCA ile kapalı.
- Ayrıntılar: §8.

**Windows'ta devam mı, başka bir bellek mimarisine geçiş mi?** Windows'ta kalınmalı, ama başlık belleğinin GPU tarafındaki temsili yeniden tasarlanmalı (sayfa başına tek VRAM aynası, §9).
- Mevcut darboğazların neredeyse hepsi işletim sisteminden bağımsız: tek thread hazırlık, baskı sezgileri, çift kopyalar. Linux'a da aynen taşınırlar.
- xmem'in kazancı son kullanıcıya dağıtılamayan yamalı bir Mesa sürücüsüne dayanıyor.
- D3D12 gereken yapı taşlarının hepsini sunuyor: reserved/tiled kaynaklar, GPU upload heap/ReBAR, `OpenExistingHeap*`, residency API'leri.

**En büyük kazanım sağlayabilecek beş değişiklik** (beklenen etki sırasıyla, hiçbiri ölçülmedi; ayrıntı §10):
1. Bellek baskısı ve temizlik döngüsünü düzeltmek (`4a622a1f` ve `ccf66aa1`).
2. Gönderim hazırlığını paralel bir "hazırla" ve kısa, sıralı bir "gönder" aşamasına bölmek.
3. Başlık belleğinin RAM'deki çift kopyalarını kaldırmak: sayfa başına ayna, VRAM öncelikli pencereler, residency API'leri.
4. CPU gidiş-dönüşlerini kaldırmak: GPU sırasıyla karşılanan çit beklemeleri, kare başı 21 MB geri kopya, kilit adımlı Present.
5. Liste çevirisinin kritik yolunu kısaltmak: texture geçişini ayrı thread'e almak, ilk kullanım işlerini çizim çevirisinden çıkarmak, geç compute pipeline politikası.

Görüntü doğruluğu için ayrıca: `defc1a28` düzeltmesi (en ucuz ve en kesin iş), `ClearUnorderedAccessViewUint`'in uygulanması (S-01) ve BVH builder.

**Bu donanımla stabil 30 native FPS ne kadar gerçekçi?** Kısa vadede (ayar ve küçük düzeltmelerle) **gerçekçi değil**. Orta vadede §10'daki 2–4 numaralı mimari değişikliklerle **mümkün ama garanti değil**. 16 GB RAM en büyük risk. Ayrıntılı bütçe hesabı: §11.
- Bugünkü oynanış: medyan 65–72 ms, ortalama ~79 ms (12,7 FPS).
- En iyi saniyelerde bile (53–60 ms) gönderim thread'i 48–55 ms meşgul.
- 33,3 ms için CPU kritik yolunun en az 2 kat kısalması gerekiyor.
- Stabil 20 FPS, §12 Faz 1–2 ile gerçekçi bir ara hedef. 45–60 FPS bu mimariyle gerçekçi değil.

---

## 2. Ölçüm gerçeği

### 2.1 Mevcut koşuların özeti
Oynanış kareleri: çizim sayısı ≥ 1000. Ortalama FPS = kare sayısı / toplam dt (yani takılmalar dahil).

| Koşu | Exe (SHA ilk 8) | Ortalama FPS | Medyan ms | p99 ms | >100 ms kare oranı | >100 ms karelerde geçen süre |
|---|---|---:|---:|---:|---:|---:|
| 11-30 13:52 (ilk, soğuk cache) | ? | 6,21 | 80,5 | 916 | %33,9 | %70,8 |
| bench 11-30 15:36 | 4D0A1205 | 7,64 | 92,3 | 603 | %35,5 | %58,0 |
| bench 11-30 16:21 | 79D5B568 | 0,50 | 981 | 14.024 | %100 | %100 |
| bench 11-30 18:51 | B8585D83 | 5,07 | 86,8 | 1.163 | %31,9 | %71,7 |
| bench 11-30 19:41 | E9DB760D | 7,85 | 84,9 | 656 | %26,1 | %54,3 |
| normal 11-30 22:00 | ? | 11,36 | 66,6 | 294 | %18,3 | %38,9 |
| normal 12-01 13:27 | ? | 10,66 | 71,5 | 370 | %21,5 | %42,2 |
| bench 12-01 13:56 | 6823C63B (release) | 8,01 | 80,2 | 606 | %24,7 | %55,1 |
| 12-01 17:39 | d802b557 (**diag**) | 2,61 | 212 | 1.846 | %100 | %100 |
| fsr-only 12-02 00:16 | d802b557 (**diag**) | 4,24 | 169 | 994 | %99 | %99,6 |
| fg-only / fsr-fg / fsr3-fg 12-02 | d802b557 (**diag**) | — | — | — | oynanış karesi yok, loglar 54 KB'ta kesiliyor | |

Sonuçlar:
- "Ortalama 10–15 FPS" ifadesi iyimser. Ölçülen ortalama 5–11 FPS.
- Toplam sürenin %39–72'si 100 ms'den uzun karelerde geçiyor. Yani asıl problem, ortalamanın kendisi kadar **takılma süresi**.

### 2.2 Ölçüm yöntemi bulguları
**P-01 — Aynı binary üzerinde hiç A/B yok** (DOĞRULANMIŞ · Kritik · Güven yüksek)
- 5 bench koşusu 5 farklı exe kullanmış (`meta-bench-*.json` → `ExeSHA256`).
- `recovery-native` vakası taban ayarları da değiştiriyor: `THIN_THREADS=4`, `PIPELINE_WORKERS=2`, `WINDOW_BUDGET_MB=256`, upscaler kapalı (`release/VIctory.ps1:536,545`). Normal koşular ise 6/3 kullanıyor.
- Yani "normal 11 FPS, bench 8 FPS" farkı exe'ye, ayara ya da sahneye bağlanamıyor.
- Çözüm: §12 Faz 0'daki ölçüm protokolü.

**P-02 — Tanılama build'i ile performans ölçülmüş** (DOĞRULANMIŞ · Kritik · Güven yüksek)
- Kurulu `victory.exe` (12-01 17:37, 18,5 MB, `d802b557…`), `victory-cargo-target\diag\victory.exe` ile birebir aynı dosya.
- `Cargo.toml` `[profile.diag]`: release'i miras alıyor ama `lto = false`, `codegen-units = 16`; belgeye göre `--features diagnostics` ile derleniyor.
- 17:39 sonrası tüm koşular bu build'le. 2,6 / 4,2 FPS sonuçları regresyon kanıtı olarak kullanılamaz.

**P-03 — HUD/Görev Yöneticisi GPU yüzdesi yanıltıcı** (DOĞRULANMIŞ · Orta)
- `VICTORY_CARD_AWAKE=1` (`host/awake.rs`) compute kuyruğunda boş döngü çalıştırıyor.
- Motorun log satırındaki "X on the GPU" değeri GPU çalışma süresi değil, **CPU'nun GPU'yu beklediği süre** (`host.rs:11183-11186`, `SUBMISSION_US[1]`).
- Normal koşularda bu 0,2–3,5 ms, yani CPU'ya bağlı bir durum.
- Kartın kendi saatine göre ana kuyruk zamanın ~%47'sinde iş tutuyor.

**P-04 — `AGENTS.md` başka bir fork'u anlatıyor** (DOĞRULANMIŞ · Orta)
- Belge şunları anlatıyor: RAZDA4A XEN, `xen` uzak deposu, `dev` dalı, RX 9060 XT, Windows 10.
- Bu depoda ise `origin`/`deneme6`, `main` dalı ve RX 7700 XT var.
- Ajanlar yanlış invariantları "korunacak" sanıyor. Örneğin RDNA4 için konan `SKIP_PIPELINES` kalkanı RDNA3'te de zorunlu sanılıyor (V-20).

**P-05 — Değişiklik hızı doğrulama hızını aşmış** (DOĞRULANMIŞ · Yüksek)
- 103 commit ~2 günde yazılmış, iki ayrı saatte 25'er commit var.
- Normal koşularda FPS 11,36 → 10,66: bu sürede ölçülebilir bir iyileşme yok.
- §7'deki üç regresyon bu dönemde girdi.

---

## 3. Belirti → kök neden zinciri

| Belirti | Ara mekanizma | Kök neden(ler) | Bulgular |
|---|---|---|---|
| RAM %93–99 | 3,3–5,1 GB sabitlenmiş paylaşımlı kopya + çakışan pencereler + tam boy CPU aynaları + kilitli port bölgeleri | Başlık belleğinin buffer/pencere başına kopyalanması; VRAM sınırları dolunca pencerelerin sistem RAM'ine düşmesi; politika yalnız açılıştaki bütçeyle bir kez hesaplanıyor | V-08, H-02, H-03, V-06 |
| Ağır takılmalar | Karede 4k–153k sayfa hatası; ~260 ms'de bir boşuna acil temizlik; liste/havuz yeniden kurma; kayıt eşzamanlılığının 1–2 işçiye kısılması | Commit/fiziksel RAM sayılarına bağlı baskı sezgisi (`4a622a1f`); `ccf66aa1`'in cap-2 beklemesi; geç compute pipeline'ının 400 ms bekleyip düşürülmesi | V-02, V-03, V-07, V-19 |
| Düşük native FPS | GPU karede ~46 ms boş | Tek thread gönderim hazırlığı (48 ms); CPU üzerinden çit beklemeleri; Present kilit adımı; liste çevirisi CPU'da karede 270 ms | V-05, H-04, H-05, V-11, V-12 |
| Dış mekânda 5 FPS | Daha fazla akış: daha çok pencere/kopya, bellek baskısı, texture reddi | Yukarıdakilerin toplamı; ayrıca açık havada RT/ambient yolu | V-02, V-08, V-09 |
| GPU %10–52 | CPU'yu bekleyen GPU; yanıltıcı ölçüm | Yukarıdaki CPU kritik yolu; `CARD_AWAKE` | V-05, P-03 |
| Siyah lekeler, karanlık iç mekân | Işınların hiçbir şey bulamaması; null/yer tutucu slotlar; sıfır okuyan görünümler | BVH builder kapalı; null yer tutucular; hizalanmamış ham ikizler | V-14, V-16, V-13 |
| Hatalı gölge/ışık, patlayan parlaklık | Bozuk pozlama geri okuması; bayat derinlik; ambient yamasının sabit gürültüsü ve sızıntıları | `defc1a28`; FSR arka ucunun UAV temizliklerinin yapılmaması; derinlik ikizi kısayolu; ambient yaması; döngü sınırları | V-01, S-01, H-08, H-07, S-02 |
| Texture bozulmaları, geç texture'lar | Başka nesnenin texture'ını tutan slotlar; geri yükseltilmeyen mip'ler; gizli 1024 tavanı | Kabul/tutma eşiği çelişkisi; `KEEP_SHOWN`; `TEXTURE_MAX` | V-09, V-10, V-15, V-21 |
| "Shader cache var ama takılıyor" | Takılmaların çoğu derleme değil | Oynanış takılmaları bellek/gönderim kaynaklı; dünyaya girişte ilk kullanım işleri; tek bir geç compute pipeline'ı (5,2 s) | V-19, V-11, §4 C-01 |

---

## 4. DOĞRULANMIŞ bulgular

### V-01 — Regresyon: `SubresourceIndex` 64 bit okunuyor; tüm geri okumalar ve ≥4096 texture kopyası reddediliyor
- **Konum:** `crates/victory-gpu/src/list.rs`
  - `copy_texture_region`, hedef: satır 1238 `u32::try_from(dst.footprint.offset)` → "destination subresource index overflow"
  - kaynak: satır 1289
  - `read_back`: satır 1430
  - Commit: `defc1a28` (2026-11-30 19:52, yalnız bu dalda). Eski kod `offset as u32` idi.
- **Kanıt:**
  - `D3D12_TEXTURE_COPY_LOCATION` içinde `SubresourceIndex` (UINT), 8 bayt hizalı ve u64 `Offset` ile başlayan `PlacedFootprint` ile bir union paylaşıyor. Üst 4 bayt tanımsız dolgu.
  - Commit öncesi koşular (11-30 13:52, 19:41): 0 overflow, 16–18 geri okuma `made=Ok`.
  - Commit sonrası koşular (11-30 22:00, 12-01 13:27): 12 WARN satırı (sayaçlar 4096'ya kadar), 16/16 `made=Err("source readback mip or plane not held")`, 0 başarı.
  - Etkilenen kaynaklar 5x1 ve 1x1 RGBA32F, yani oyunun kare başı parlaklık/pozlama ölçümleri.
  - Aynı commit `copy_resource`'ta (1096-1104) host şekilleri farklıysa (mip tavanı/baskı yüzünden) bütün kopyaları reddediyor.
- **Önem / Güven:** Kritik / Yüksek
- **Çözüm:**
  - Üç noktada da `as u32` ile kırpmak; üst bitleri dolu bir birim testi eklemek.
  - Farklı host şekilleri için kopyayı reddetmek yerine alt kaynakları eşlemek.

### V-02 — Acil bellek temizliği boşuna, sık ve kayıt thread'lerinin üzerinde çalışıyor
- **Konum:** `crates/victory-gpu/src/host.rs`
  - `other_memory_pressure` 318-324 (commit `4a622a1f`, 2026-11-30 16:28, yalnız bu dalda): seviye 1 için `local_pct>=95 || physical<=512MiB`; seviye 2 için `physical<=256MiB && commit<3.5GiB`.
  - `current_pressure_level` 362-369: bu sonuç `soften_futile`'dan **sonra** `max` ile uygulanıyor, yani boşuna-temizlik geri çekilmesi bu tetikleyicileri hiç kapsamıyor.
  - `emergency_reclaim` 5147-5245: `list::drain_idle()` (`list.rs:339`), `trim_upload_pool(0)`, `send::trim`, `let_go_idle` çağırıyor.
  - Bu temizlik `HostList::close` (7871), `list/thin.rs:339`, `fresh_list` (`list.rs:330`) ve `make_prelude` (5250) içinde satır içi çalışıyor.
  - `reclaim_cooldown` (283): commit < 1 GiB iken bekleme süresi 250 ms.
- **Kanıt (fsr-only koşusu):**
  - 139 temizlik satırı; kazanç pratikte sıfır: `commit_before_mb=2570 commit_after_mb=2572`, `1152→1160`.
  - Aralık ~260 ms (21:18:09.26 / 09.53 / 09.78 / 10.11 …).
  - ~5 dakikada 19.534 host listesi yeniden kuruldu; liste kurma karede 7–28 ms (bir karede 86,4 ms).
  - Koşular arasında commit payı ile FPS birlikte düşüyor:

    | Koşu | En düşük commit payı | FPS | Temizlik |
    |---|---|---:|---:|
    | normal 11-30 | 9,4 GB | 11,4 | 0 |
    | normal 12-01 | 9,1 GB | 10,7 | 0 |
    | bench 12-01 | 5,5 GB | 8,0 | 0 |
    | bench 11-30 19:41 | 1,25 GB | 7,9 | 22 |
    | 12-01 17:39 | 0,2 GB | 2,6 | 91 |
    | fsr-only | 0,97 GB | 4,2 | 139 |

    Bu bir korelasyon: build ve ayarlar da farklı.
- **Önem / Güven:** Kritik / Yüksek
- **Çözüm:**
  - Geri çekilmeyi tüm baskı kaynaklarına uygulamak.
  - Proaktif (OOM olmayan) temizlikte boş listeleri boşaltmamak ve havuzları sıfıra indirmemek.
  - Temizliği kayıt thread'lerinden 1 Hz süpürme thread'ine taşımak.
  - "Acil durum"u gerçek bir allocation hatasına bağlamak.
  - Yapılandırma: sabit ve büyük bir sayfa dosyası.

### V-03 — Regresyon: baskı altında her yeni kayıt 4 ms bekletiliyor
- **Konum:** `crates/victory-gpu/src/list/thin.rs` `admission_wait_ms` 183-227 (commit `ccf66aa1`, 2026-11-30 16:28). `WorkPermit::acquire` 196-218; `host.rs:386` `recording_concurrency_cap`.
- **Kanıt:**
  - Seviye 1'de (cap 2) her yeni kayıt 4 ms'ye kadar bekliyor. Önceden bekleme yalnız cap 1'deydi ve 2 ms'ydi. Eski yorum, cap 2'de beklemenin "GPU boştayken bile her yeni grubu geciktirdiğini" söylüyordu.
  - 10:28:35–10:29:37 arasında 7.168 kaçış var: en az 28,7 s toplam duraksama.
  - V-02'nin seviye-1 kuralı oynanışın neredeyse tamamında geçerli olduğu için kısma kalıcı hale geliyor.
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:** cap 2'de beklemeyi kaldırmak (eski davranış), ya da gönderim hattı tam o kaydı bekliyorsa beklememek. Kısmayı VRAM yüzdesinden ayırmak.

### V-04 — Bellek baskısı eşikleri büyük ölçüde VRAM kullanımını ölçüyor
- **Konum:** `host.rs:267-268` (`EMERGENCY_COMMIT_BYTES` 2,5 GiB, `ELEVATED` 3,5 GiB); `residency.rs:138-140`. Kodun kendi yorumu: "most of this process's commit is the card's own memory, not resident (#333)".
- **Kanıt:**
  - Private 19,5 GB − bellekte duran 5,2 GB ≈ 14 GB. Bu, ~8,5–9,3 GB VRAM ile dışarı sayfalanmış verinin toplamına denk.
  - Monitörde 8,8 → 17,1 GB sıçrama tam dünyaya girişte (VRAM 1,5 → 8,4–8,9 GB).
- **Önem / Güven:** Yüksek / Orta–Yüksek. Kod ve sayılar doğrulanmış; WDDM commit muhasebesinin ayrıntısı güçlü hipotez.
- **Çözüm:** Baskıyı süreç başına private *resident* bellek ve DXGI bütçeleriyle ölçmek; sistem commit sayısını yalnız gerçek OOM sınırı için kullanmak.

### V-05 — Kare hızı tavanını tek bir gönderim thread'i belirliyor
- **Konum:**
  - `crates/victory-gpu/src/queue/behind.rs` `started()` 920-955 (tek `victory-submit` thread'i), `Job::go` 765.
  - `host.rs` `Host::submit_with` 6904-7310: `self.submitted` kilidi 6919'da alınıp ExecuteCommandLists (7286) ve Signal (7289) bitene kadar tutuluyor.
- **Kanıt:**
  - Thread karede 56,3 ms meşgul, bunun 48,0 ms'si hazırlık:
    - başlık belleği kopyaları 15,2 ms (64,9 MB);
    - snapshot'lar 14,9 MB (`take_snapshots`, 7178);
    - heap kaydı beklemeleri 5,1 ms (7243);
    - 24,5 MB'ın GPU'ya gönderimi 6,8 ms.
  - En iyi saniyelerde (53–60 ms kareler) thread 48–55 ms meşgul.
  - Kare süresiyle korelasyonlar: GPU'nun gönderim arkasında beklemesi 0,64; Present beklemesi 0,61; gönderim işi 0,56.
- **Önem / Güven:** Kritik / Yüksek
- **Çözüm:**
  - Hazırlığı (yenileme, snapshot, liste başı prelude'lar) liste kapanırken işçi havuzunda ve `submitted` kilidi dışında yapmak.
  - Sıralı aşamayı yalnız ExecuteCommandLists, Signal ve uçuş hattına itme ile sınırlamak.
  - Önce `VICTORY_PHASE2_PROFILE=1` ile 48 ms'nin dağılımını ölçmek.

### V-06 — Residency yönetimi yok; politika açılış bütçesiyle bir kez hesaplanıyor
- **Konum:**
  - `victory-gpu` içinde `Evict`, `SetResidencyPriority` ve `RegisterVideoMemoryBudgetChangeNotificationEvent` hiç kullanılmıyor (denetimi yürüten tarafından grep ile doğrulandı). `MakeResident` yalnız `host.rs:631`'de.
  - `residency.rs:499` `vram_policy()` bir `OnceLock`.
- **Kanıt:**
  - Politika 11.312 MB açılış bütçesiyle kuruluyor.
  - Bütçe oyun sırasında 10.584'e, FSR koşusunda 8.639–8.690'a, kısa süre de 6.793 MB'a düşüyor.
  - VRAM, küçülen bütçenin %96–99'unda.
  - "already on the card is brought up to date although the card has no room" 467.000 kez (`draw.rs:3508`).
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:**
  - Render hedefleri, kart kopyaları ve BAR pencereleri için `SetResidencyPriority` HIGH; texture havuzu için NORMAL/LOW.
  - Boş havuz bloklarını `Evict` etmek.
  - Bütçe değişim bildirimiyle sınırları yeniden hesaplamak.

### V-07 — Aynı başlık baytları birden çok pencerede kopyalanıyor (RAM'de 1,25 GB tekrar)
- **Konum:** `crates/victory-gpu/src/shadow.rs`: `WINDOW` 4 MiB, `window()`/`grid` 6364-6400, `loose()` 6608-6660.
- **Kanıt:**
  - `VICTORY_WINDOW_KB=512` yalnız uzunluk verilen isteklere uygulanıyor; uzunluksuz istekler hep 4 MiB hücre kullanıyor.
  - fsr-only koşusunun sonundaki log:
    - "the 3704 MB of windows lie over 2455 MB of title memory";
    - "of the windows alive, 1713 MB lie between the lowest and highest address asked for";
    - "524 asked for without a length 2096 MB";
    - baştan beri 3.170 pencere (4.243 MB) bırakılıp yeniden kurulmuş.
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:**
  - Asıl çözüm H-02'deki sayfa başına tek ayna.
  - Ara adım: uzunluksuz isteklerin ince ızgaradaki pencereyi yeniden kullanması; `WINDOW_KB=4096` (çakışmasız) ile mevcut ayarın A/B'si.

### V-08 — VRAM'de yer varken pencereler sistem RAM'ine düşüyor
- **Konum:**
  - `shadow.rs` `loose()` sırası: port/in-place → BAR (`window_mapped_for`, 802 ve 6688; `VICTORY_WINDOWS_BAR_MB=1024`, %85) → Direct VRAM (`window_room_for` 838; `VICTORY_CARD_WINDOWS_MB=768`, %70; 4 GiB altındaki pencereler hiç Direct olmuyor) → `shared_buffer` (sistem RAM'i).
  - Sayaçlar: `shared_census` (`shadow.rs:573`), `live_span_bytes` (`shadow.rs:588`).
- **Kanıt (heartbeat):**
  - `buffer_mirror_span_mib` tek adımda 14 → 2.154–2.254'e çıkıyor. Bu tek bir buffer değil, dünyaya giriş patlaması: "host copies in the card's memory: 822 copies 2234 MB".
  - Ardından `shared_copies_mb=[28, 347→3106, 0]` (ikinci slot: pencere kopyaları) ve `shared_mb` 5.128 MB'a kadar çıkıyor.
  - Bu sırada `vram_mb` 9,2 GB / bütçe 10,6 GB.
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:**
  - Pencerelere boştaki texture'lara göre VRAM önceliği vermek (texture yeniden yüklenebilir; sistem RAM'indeki bir pencere her çizimde PCIe okuması ve sabitlenmiş RAM demek).
  - Mutlak sınırlar yerine canlı bütçeye göre sınırlar kullanmak.
  - Boş fiziksel RAM < ~2 GB iken pencereleri asla paylaşımlı sistem RAM'ine koymamak.

### V-09 — Texture kabul ve tahliye politikası kendisiyle çelişiyor; kuyruk açlıktan ölüyor
- **Konum:**
  - `crates/victory-gpu/src/resource.rs`: `room_now` 1894-1928, `queue_counted_use` 1934, `queue_room_line` 1941, `targets_room_kept` 1992 (2.560 MB ayrılmış).
  - `residency.rs` `vram_keep_for` 563-587.
  - `draw.rs` 3438 (`if !room`), 3494.
- **Kanıt:**
  - Bütçe 10.589 MB × %75 ≈ 7,9 GB kabul çizgisi; kullanım 9,3 GB, yani "room" hiç true olmuyor.
  - `KEEP_PERCENT=60` < `ROOM_PERCENT=75`: bütçenin %65'i aşıldığında boştaki texture'lar ulaşılamayacak bir %53'e doğru tahliye ediliyor.
  - TEX_HEALTH: `refused_no_room=2,986,581`, `null_no_room=10,103`.
  - Kuyruk: "55811 slots, 18703 due (the oldest written 3299 frames ago)".
  - Belleği bekledikten sonra gösterilenlerde ortalama gecikme 38.438 ms; %99'u 32 s'den uzun.
  - Değerler launcher'ın Medium ayarından geliyor (`release/VIctory.ps1:139`).
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:**
  - 12 GB için ROOM ≈ %90, KEEP ≥ ROOM+5; hedef rezervini ölçülen render hedefi boyutundan almak.
  - Yalnız kabul başarısız olduğunda tahliye etmek: en az yakın zamanda kullanılan ve referanssız olan önce.
  - Bu karede gerçekten okunan slotlara öncelik vermek.

### V-10 — Düşürülen mip'ler pratikte hiç geri yükseltilmiyor
- **Konum:** `resource.rs` `want_level` 1494-1501 (`LAST_ROOM` yoksa erken dönüyor), `reduce_levels` 1887; `draw.rs` 3456-3483.
- **Kanıt:** "28262 made without their largest levels, 21 given them back, 45656 asks while still no room".
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:** Yer açılınca, kullanıma göre tetiklenen bir arka plan geri yükseltme geçişi (`hosted()` içinden; yalnız görünüm yeniden yazılınca değil).

### V-11 — Liste çevirisi pahalı ve dünyaya girişte patlıyor
- **Konum:** `list/thin.rs` `Recording::run` 297-365, `start` 440.
- **Kanıt:**
  - Karede 39.514 çağrı, 270 ms CPU (çağrı başına ~6,8 µs; modülün yorumu 3,5 µs diyor). Kare süresiyle korelasyon 0,54.
  - Dünyaya girişte 11.834 çağrı 2.712 ms sürüyor (229 µs/çağrı). Bu pencerede yalnız 26 pipeline alınmış, yani yavaşlık pipeline derlemesinden değil.
- **Önem / Güven:** Yüksek / Yüksek. Maliyet doğrulanmış; giriş patlamasının nedeni (çizim içindeki ilk kullanım texture/yükleme işleri) güçlü hipotez.
- **Çözüm:** Kayıt başı çeviri süresi histogramı eklemek; ilk kullanım işlerini çizim çevirisinden çıkarmak.

### V-12 — ~24 ms'lik heap texture geçişi her karede tek bir çeviri thread'inde satır içi çalışıyor
- **Konum:** `draw.rs` ~2890-2958, `heap_textures` 3126. Yalnız buffer görünümü kısmı `victory-aside`'a gidiyor.
- **Kanıt:** Karede "heap buffers 1.0 passes 23.7 ms".
- **Önem / Güven:** Orta–Yüksek / Yüksek
- **Çözüm:** `heap_textures`'ı aside thread'ine taşımak; listenin Close çağrısı onu beklesin (buffer geçişinde olduğu gibi).

### V-13 — 16 bayta hizalanmamış ham buffer ikizleri her zaman null; shader'lar sıfır okuyor
- **Konum:** `crates/victory-gpu/src/descriptor/host.rs` `buffer_srv` 4757-4762, `move_raw` 4613-4637, `twin_window` 4642; `HostHeap::twin` 3532; shader tarafı `crates/victory-shader/src/emit/lower.rs` `raw_twin` 8205-8218.
- **Kanıt:**
  - Üç koşunun her kare satırında hizasız sayısı null sayısına eşit: 68.694/68.694, 39.995/39.995, 75.061/75.061 (karede 107–851).
  - `move_raw` adresi `word(0) | word(1) << 32` olarak kuruyor ama `dword1[31:16]`'yı (stride/swizzle bitleri) maskelemiyor; `book.rs` `decode` ise `w(1) & 0xffff` ile maskeliyor. Ayrıca `word(2) == bytes` şartı arıyor.
- **Önem / Güven:** Yüksek / Yüksek (olduğu kesin); görsel etkisi orta güvenle.
- **Çözüm:** Adres bitlerini maskelemek ve kayıt sayısını eleman cinsinden kabul etmek. Daha iyisi: görünüm başlangıcını aşağı hizalayıp 16 baytın altındaki ofseti shader'a geçirmek, ya da bu görünümleri mevcut `shadow::exact()` kopyalarından vermek.

### V-14 — Işın izleme yapısı (BVH) builder'ı kapalı; `VICTORY_AMBIENT*` bunu örtüyor
- **Konum:** `crates/victory-gpu/src/pipeline.rs` `builder_runs` 444-470 (`VICTORY_BVH_BUILDER=1` şart; launcher bunu yalnız "Ray tracing: Software" seçilince koyuyor); `draw.rs` `dispatch` 3775-3786 builder dispatch'lerini düşürüyor; `ambient.rs`.
- **Kanıt:**
  - "builder dispatches suppressed since start: 912500" (karede ~230–374). Karede düşen 364 çizimin hepsi bu; pipeline eksikliği değil.
  - Oyun `core_bvh4.rpf` dosyasını açıyor.
  - `ambient.rs` başlığı kendisi söylüyor: builder olmadan oyunun ışınları hiçbir şey bulmuyor; lamba/güneş ulaşmayan duvarlar karanlık; probe belleğindeki çöp karo blokları halinde görünüyor.
  - RAISE shader'ı çöpü atmıyor, `max(was, found)` ile sınırlayıp tutuyor (482).
- **Önem / Güven:** Yüksek / Yüksek (kapalı olduğu kesin); görsel eşleme güçlü hipotez.
- **Çözüm:**
  - Builder'ın tüm aşamalarını çevrilebilir hale getirip varsayılan açmak.
  - O zamana kadar çöpü sınırlamak yerine resolve/probe geçmişini sıfırlamak.

### V-15 — Slotlar başka bir texture'ı göstermeye devam ediyor (`VICTORY_KEEP_SHOWN=2`)
- **Konum:** `descriptor/host.rs` `mirror` 4105-4140 (4123: `room_ok = matches!(kin, Moved|Sized) || room_lately()`), `kin` 5606, `Kin::kept` 5595.
- **Kanıt:**
  - "80061 of the same kind elsewhere … 17307 others … 87691 of them kept what they showed meanwhile".
  - "Moved" aynı descriptor kelimeleri demek, yani aynı tanıma sahip *başka* bir kaynak.
- **Önem / Güven:** Yüksek / Yüksek (kod + log); görsel etki güçlü hipotez.
- **Çözüm:** Yalnız Same/Sized'ı tutmak (aynı texture'ın başka mip'i). Gerisi için nötr texture göstermek.

### V-16 — Bekleyen slotlar NULL'a çevriliyor; 2D dışı boyutlar nötr texture almıyor
- **Konum:**
  - `descriptor/host.rs` 4186-4192 (`kept = if later { None }` → `null_for`).
  - `neutral_for` 624-653: yalnız Texture2D ve 2D-dizi gri 1x1 alıyor; küp, 3D ve 1D null (siyah) kalıyor.
  - `texture_slot_gone` 2643-2677: no-room durumunda AWAY bekleme süresi 500 ms'ye iniyor. Kodun kendi yorumu bunun 0,3–2 s siyah yüz ve posterlere yol açtığını söylüyor.
- **Kanıt:** `null_no_room=10,103`, `null_unmapped=679`.
- **Önem / Güven:** Orta–Yüksek / Yüksek
- **Çözüm:** Her boyut ve formatta güvenli nötr kaynak kullanmak; 500 ms istisnasını kaldırmak.

### V-17 — Yamalı kayıt noktalarının kaçırdığı descriptor yazımları sınırlı bir yedek yolla yakalanıyor
- **Konum:** `crates/victory-gpu/src/port_descriptors.rs` `check_every` 261 (8 karede bir), `check_budget` 268 (karede 16 sayfa), `to_check` 308; `descriptor.rs` `sync_heaps` 420-460.
- **Kanıt:**
  - Karede 314,54 "view records no store told of"; toplam 397.605.
  - Yedek yol ~224 kare satırının 119'unda 16,0 sayfada doymuş.
  - Kaçırılan yazıcılar: `0x7ff8b770c26f (not the title's)` 117.200 ve `title+0x18849c` 98.482.
- **Önem / Güven:** Yüksek / Yüksek
- **Çözüm:** Kalan yazıcıları da kancalamak (memcpy kancası yalnız başlık import'larını kapsıyor); bütçeyi doyunca uyarlanabilir yapmak; ya da heap'i koruma sayfalarıyla izlemek.

### V-18 — Fiziksel sayfalar başka adresten yazılınca texture'lar bayat kalıyor
- **Konum:** `draw.rs` 3341-3362 (uyarı); `RECHECK_FRAMES = [4,12,40,120,400]` (1182), son kontrolden sonra slot "tamam" sayılıyor.
- **Kanıt:** 92 uyarı (bench koşusunda 113); `frames_after_upload` 571'e kadar; neredeyse hepsinde `blocks_shown_elsewhere > 0`.
- **Önem / Güven:** Orta / Yüksek
- **Çözüm:** Yazımları fiziksel sayfa düzeyinde izlemek (xmem eşlemeleri zaten biliyor).

### V-19 — Geç gelen compute pipeline'ları 2×400 ms bekletip yine düşürülüyor
- **Konum:** `crates/victory-gpu/src/pipeline/make.rs`
  - `ready_state` 443, `wait` 515-616;
  - `critical_compute` 523-527 (`frame < 180`);
  - geç bütçe min(5000, 400) = 400 ms (503-512);
  - işçiler LOWEST/BELOW_NORMAL önceliğinde (812-817).
- **Kanıt:**
  - Compute `41217059b1eb768a` ilk kez 10:29:36.41'de (kare 2264) bağlanıyor; iki kez 400 ms bekleniyor, ikisi de `made=false`; pipeline 5,2 s sonra hazır.
  - Bu 5 saniyelik pencerede p95 816 ms, en uzun kare 1.411 ms.
  - Bu oyunda dünyaya giriş ≈ kare 2046, yani `frame < 180` istisnası hiç devreye girmiyor.
- **Önem / Güven:** Orta / Yüksek
- **Çözüm:** "Başlangıç"ı kare sayısına değil dünyaya girişe bağlamak; kritik olmayan compute için bekleyip düşürmek yerine hemen düşürmek ya da ertelemek; bir çizim beklerken işçi önceliğini yükseltmek.

### V-20 — RDNA4 için konmuş "çökme kalkanı" RDNA3'te saç gölgesi geçişini düşürüyor
- **Konum:** `release/VIctory.ps1:108`: `VICTORY_SKIP_PIPELINES = '240cb516c1af0bc3'`, yorum "RDNA4 driver crash in one hair-shadow shader". Koşulsuz uygulanıyor.
- **Önem / Güven:** Düşük–Orta / Yüksek
- **Çözüm:** Yalnız RDNA4'te uygulamak; RX 7700 XT'de kaldırıp çökme olup olmadığını test etmek.

### V-21 — `VICTORY_TEXTURE_MAX=1024` her kalite modunda gizli ve kalıcı bir kalite tavanı
- **Konum:** `resource.rs` `over_cap` 1336-1359, `base_level` 1365-1391, `hosted` 1739-1748. `release/VIctory.ps1:138-139`: High **ve** Medium'da 1024; Low/Performance'ta 512.
- **Kanıt:**
  - Kenarı 1024'ü aşan her mip'li 2D texture, VRAM boşken bile üst seviye(ler)i olmadan oluşturuluyor.
  - Tavanlı texture'lar texture deposundan bütün olarak ön doldurulamıyor (1741).
  - `from_base` (`descriptor/host.rs:5513`) görünümleri kaydırıyor; açık `SampleLevel`/`Load` kullanan shader'lar daha kaba bir mip ya da aralık dışı (sıfır) okuyabilir.
- **Önem / Güven:** Orta / Yüksek
- **Çözüm:** 12 GB'ta 0 (tavansız) ya da 2048; tavansız varsayılan, yalnız VRAM ≥ %90'da kademeli düşürme. Kullanıcı "High" seçtiğinde gerçekten tam kalite almalı.

### V-22 — Launcher ayarları motora doğru ulaşıyor, ama varsayılanlar ölçülmemiş deneyler
- **Kanıt:**
  - Ayar dosyasındaki 107 değişkenin tamamı kod tarafından okunuyor (`MIMALLOC_*` mimalloc kütüphanesi tarafından; mimalloc varsayılan özellik).
  - `victory.ini`'deki Extra (`VICTORY_TEXTURE_QUEUE_EVICT=1`) ortama geçiyor.
  - Taban ortamı her zaman `VICTORY_PORT_CONSTANTS=1`, `VICTORY_PORT_ALL=1` (`VIctory.ps1:112`), `VICTORY_PORT_CBV=1` (114), `VICTORY_WINDOWS_BAR_MB=1024` (119) ve `AMBIENT 0.75/1.5/1.0` (88) koyuyor.
  - `docs/reports/checkpoint-02.md` (başka fork, RX 9060 XT): `PORT_CONSTANTS=1` aynı FPS ve daha kötü p99 verdi; tüm port'lar açıkken 0,2 FPS ile REDDEDİLDİ.
  - Bu makinede bu varsayılanlar için A/B yok.
- **Önem / Güven:** Orta / Yüksek
- **Çözüm:** Her taban varsayılanı Faz 0 protokolüyle tek tek A/B'lemek; kazanç kanıtlanmayanı opt-in yapmak.

### V-23 — `scripts/play.ps1` FidelityFX klasörünü siliyor
- **Konum:** `scripts/play.ps1:33`, `VICTORY_FIDELITYFX_DIR`'ı temizliyor. victory-amd `599d9ae` bunu düzeltmişti.
- **Önem / Güven:** Düşük / Yüksek
- **Çözüm:** Tek satır.

### V-24 — Bariyerler aşırı muhafazakâr
- **Konum:** `list.rs` `barrier` 937-976, `host_barrier` 862-919; split bariyerler 871 (BEGIN atılıyor, END tam bariyer oluyor); global UAV 1798 ve 2371; çizim başı `ensure_state` (`draw.rs` 2310, 2330, 5868, 5891).
- **Kanıt:**
  - Karede 1.179 bariyer çağrısı, birleştirmeden sonra 894.
  - Her başlık buffer geçişi global bir UAV bariyerine dönüşüyor; texture geçişleri alt kaynakları yok sayıp tüm kaynağa uygulanıyor.
- **Önem / Güven:** Orta / Yüksek (kod). GPU yarı boşken bugünkü sınırlayıcı değil. Mip zinciri doğruluk riski doğrulanmamış ihtimal.
- **Çözüm:** CPU yolu düzeldikten sonra enhanced barrier ve alt kaynak düzeyinde geçişler.

### C-01 — "Shader cache var ama takılıyor": oynanışta cache çalışıyor, takılmaların kaynağı başka (DOĞRULANMIŞ)
- **Kanıt:**
  - Shader cache: `hits=3132 misses=0`.
  - Pipeline kütüphanesi: `loaded=2703`, `made=181`. 2.884 pipeline'ın 2.873'ü oynanıştan önce hazır; oynanış sırasında yalnız 11 alınmış.
  - "shader translated" satırı isabette de basılıyor (`pipeline.rs:179`). Kütüphane ~135 B/pipeline (363 KB), çünkü asıl binary'ler AMD sürücü cache'inde.
  - Sürücü güncellemesinden sonra kütüphane reddediliyor (0x887E0002) ve 2.493 derleme yeniden yapılıyor; bir koşuda da E_INVALIDARG ile reddedilmiş.
  - En kötü kare (8,5 s, dünyaya giriş): 257 ilk bağlama + 110 port bölgesi açma. Bu derleme değil, yükleme ve bölge açma.
- **Ek bulgu:** `warm` pipeline kütüphanesini hiç yazmıyor (`apps/victory/src/warm.rs` `make` 302-320; `use_pipeline_cache` hiç çağrılmıyor), yalnız sürücü cache'ini ısıtıyor.
- **Ek bulgu:** Kütüphane kaydı (belgelere göre 1,3–1,5 GB) bir pipeline işçisinde ve baskı denetimi olmadan yapılıyor (`library.rs` `save_every` 679, `save` 702; çağrı `make.rs:835`).
- **Çözüm:** foxhound'un kayıt kısıtlaması (§8); 50 ms'den yavaş kütüphane yüklemelerini loglamak; sürücü güncellemesinden sonra tam yeniden derleme beklenmeli ve launcher bunu kullanıcıya söylemeli.

---

## 5. GÜÇLÜ HİPOTEZLER

### H-01 — Fiziksel RAM aşırı yüklü; başlık → kopya yenilemeleri sayfa hatasıyla sınırlı
- **Kanıt:**
  - Boş fiziksel RAM tüm koşularda 76–1.900 MB.
  - Paylaşımlı GPU belleği (sabitlenmiş sistem RAM'i) 3,3–5,1 GB, buna `OpenExistingHeap*` ile kilitli 788 MB port bölgesi ekleniyor.
  - Oynanış copystat'ı: karede 16–17 gönderim, 4k–153k sayfa hatası.
  - "Moves" (`copy_mapped`, `host.rs`~10440) karede 13–243 ms sürüyor, değişen veri yalnız 15–130 MB.
  - 3 koşudan 44 örnekte sayfa hatası ile taşıma süresi arasında r = 0,77 (ortalama 30,6k hata, 52,9 ms).
  - Private 19,5–20,7 GB, bellekte duran 2,3–5,9 GB.
- **Önem / Güven:** Kritik / Yüksek (sayımlar doğrulanmış, nedensellik güçlü hipotez).
- **Çözüm:** V-07, V-08 ve H-02 ile RAM çift yerleşimini kaldırmak; sabitlenmiş NON_LOCAL belleği fiziksel RAM'e göre sınırlamak; ancak ondan sonra kopyaları ayarlamak.
- **Doğrulama deneyi:** 32 GB RAM ile tek bir A/B, bellek kaynaklı yavaşlığı CPU kaynaklı yavaşlıktan ayırır. Bu bir çözüm değil, teşhis.

### H-02 — Büyük kart buffer'ları için tam boy CPU aynası (RAM çift yerleşimi)
- **Konum:** `shadow.rs` `cpu_backing` 275-293 (her kart buffer'ı için `vec![0u8; len]`, 6286-6305; `by_address` arena 6531-6550). Ayna gerektirmeyen `CardCpu::Direct` yalnız pencerelerde var.
- **Kanıt:** "our own allocations: 1932 MB … larger 1233 MB in 188"; tavan `VICTORY_CARD_BUFFERS_MB=1024`.
- **Önem / Güven:** Orta–Yüksek / Orta
- **Çözüm:** Hiç yazılmadığı bildirilen kart buffer'ları için Direct mod; ayna baytlarını yalnız hem CPU'nun hem shader'ların yazdığı aralıklarda tutmak.

### H-03 — GPU sistem RAM'indeki 3–5 GB'lık pencereleri her karede PCIe üzerinden okuyor; kartın "meşgul" zamanının bir kısmı bekleme
- **Kanıt:**
  - Pencerelerin üçüncü yolu `shared_buffer`, yani CUSTOM WRITE_BACK L0 sistem belleği (V-08).
  - Ana kuyruk ~35–37 ms iş tutuyor. Series S için yazılmış bir oyunun RX 7700 XT'de bu kadar GPU zamanı alması verimsizlik işareti (global UAV bariyerleri, PCIe okumaları, kopya karşılaştırma geçişleri).
  - FSR koşusunda VRAM 8,6/8,69 GB iken CPU'nun GPU beklemesi 19–78 ms'ye çıkıyor.
- **Önem / Güven:** Yüksek / Orta
- **Çözüm:** V-08; doğrulamak için Radeon GPU Profiler ile bir kare yakalamak.

### H-04 — GPU sırasının zaten garanti ettiği çit beklemeleri CPU üzerinden yapılıyor
- **Konum:** `behind.rs` `Job::met_fast` 678 (`fence::completed(fence) >= value` şartı); `host.rs` `late_signal` 4162, sinyali relay geri kopyalamayı bitirene kadar tutuyor; `poke` 6333 → `release_held`.
- **Kanıt:**
  - Karede 17,9 çit sinyali "set behind flights".
  - Tüm başlık kuyrukları tek bir host DIRECT kuyruğuna gidiyor (`host.rs:1583`).
  - Bellek değeri beklemelerinde kısayol var (`will_meet`/`late_met_known`); çit beklemelerinde yalnız birleşik parçalarda.
  - Kuyrukta ~11 iş beklerken gönderim thread'i karede ~23 ms boş.
- **Önem / Güven:** Yüksek / Orta
- **Çözüm:** Eşleşen sinyal aynı host kuyruğunda uçuştaki bir gönderimin arkasında sıradaysa `Job::Wait`'i karşılanmış saymak. Hattın neden bloklandığını gerekçeye göre sayan bir sayaç eklemek.

### H-05 — `SUBMIT_FRAMES=1` Present'te kilit adımı yaratıyor
- **Konum:** `behind.rs` `present` 1075-1088, `frames_most` 882; `VIctory.ps1`: ≤12 thread'li CPU'lar için `SUBMIT_FRAMES=1`.
- **Kanıt:** Başlık thread'leri karede 27,8 ms Present'te bekliyor; kare süresiyle korelasyon 0,61. Bekleme doğrulanmış; değiştirmenin kazancı doğrulanmamış.
- **Önem / Güven:** Yüksek / Orta
- **Çözüm:** `SUBMIT_FRAMES=2` A/B'si; bellek ve gecikmeyi izlemek.

### H-06 — Kare başı ~21,4 MB GPU→CPU geri kopya
- **Konum:** `host.rs` `relay_worker` 4430, `send_late` 6631 (`LATE_WAIT_LISTS=128` sınırı karede 0,4 kez vuruyor, 1–6 ms).
- **Kanıt:**
  - Motorun kendi kare satırı: "copying back 21.2–21.5 MB" ve 13–18,6 ms. Agent sayacı: 21,8 MB ve 19,3 ms landing.
  - Neredeyse sabit miktar, bunun sürekli aynı aralıkların geri getirildiğine işaret ediyor.
- **Önem / Güven:** Orta–Yüksek / Orta
- **Çözüm:** Hangi aralıkların geri geldiğini ve CPU'nun bunları gerçekten okuyup okumadığını loglamak. Okunmayanlar için geri kopyayı kaldırmak. `LATE_WAIT_LISTS=256` A/B'si.

### H-07 — Ambient yamasının kendisi artefakt üretiyor
- **Konum:** `ambient.rs` `raise`:
  - 425: sabit uzamsal hash gürültüsü, piksele göre sabit olduğu için zamansal birikim temizleyemiyor;
  - derinliğe göre ağırlıklı probe seçimi, siluetlerde hale;
  - "ekranda olmayan, ekranda olan kadar ışık yayar" varsayımı, kıvrım AO'su dışında örtme yok: ışık sızıntısı ve iç/dış mekân uyumsuzluğu;
  - `cap_reflect` 375, `clear_air` 353.
- **Önem / Güven:** Orta / Orta
- **Çözüm:** Kalıcı çözüm V-14. Ara çözüm olarak tutulacaksa zamanla değişen gürültü, örtme farkındalığı ve derinlik kenarı koruması.

### H-08 — Derinlik ikizi kısayolu: compute bayat derinlik görüyor
- **Konum:** `host.rs` `record_twin_copy` 2370-2379 ("shortcut: the depth plane's twin is not given the plane").
- **Kanıt:**
  - "1983 times not given back to a twin". Bu sayaç yalnız derinlik tarafına yazıldıktan sonra artıyor; yorumdaki "o düzleme ikizin geçişinden başka kimse yazmaz" varsayımıyla çelişiyor.
  - Etkilenenler 1280x736 R32G8X24 ve 1280x720 D16S8 (D24S8'e çevriliyor).
- **Önem / Güven:** Orta / Orta
- **Çözüm:** Derinlik → R32F ikiz geçişi.

### H-09 — Kilit paylaşımı, öncelik ters dönmesi ve spin'ler
- **Konum:**
  - 6 thread'lik geniş havuzun tek `turn` kilidi (`shadow.rs:2133`) hem gönderim (yenileme/snapshot) hem relay (`find_all`, `host.rs:4544`) tarafından kullanılıyor.
  - ABOVE_NORMAL `victory-submit`, NORMAL yardımcıları (`HELPER_PRIORITY=0`, `cores.rs:299`) ve LOWEST pipeline işçilerini bekliyor.
  - `VICTORY_WIDE_SPIN=100` 6 thread'i her partiden sonra 100 µs döndürüyor.
  - `frame.rs` `sleep_precise` başlık kare beklemesinde 1,5 ms spin yapıyor.
  - Bunlar 12 mantıksal çekirdekte başlık thread'leri artı ~17 meşgul motor thread'iyle çalışıyor.
- **Kilitlenme:** kilit sıralaması döngüsü bulunamadı.
- **Önem / Güven:** Orta / Orta
- **Çözüm:** `HELPER_PRIORITY=1` ve `WIDE_SPIN=0` A/B'si; relay'e ayrı bir geniş havuz vermek.

### H-10 — Yazma takibinin maliyeti
- **Konum:** VEH işleyicisi `watch.rs:4132` + `VirtualProtect` (`protect_alias` 3225); `parts_since` korumalı görünümler için `WHOLE` döndürüyor (`watch.rs:90`); `GetWriteWatch` (`kernel_written` 785).
- **Kanıt:**
  - Başlık thread'lerinde karede 160–660 koruma hatası.
  - GetWriteWatch karede 4–5,7 GB tarıyor ama değişen yalnız 15–130 MB (%99,5 değişmemiş); karede 7–24 ms.
- **Önem / Güven:** Orta / Orta
- **Çözüm:** Buffer başına "yeni bir şey yok" kararını günlükten daha erken vermek; sıcak blokları daha seyrek yeniden korumaya almak; mümkün olan yerde 4 KiB parçalar. foxhound `5126fa3` ve `8ecf5ab` (§8).

### H-11 — `da5c92a4` (#98) yüz invariantı için risk
- **Konum:** `make.rs:554-558`, kritik compute yolu 523-527 (kare < 180 ya da kafa blend-shape shader'ı `61e54e90adccaf6a`).
- **Kanıt:** Bayat kare numarasıyla gelen çağıran artık hiç beklemeden dönüyor. xmem'deki inceleme yorumu bunun çizimin kaçırılmasına yol açacağını söylemişti; upstream'de benimsenmedi.
- **Önem / Güven:** Orta / Orta
- **Çözüm:** Bayat çağıranı yeni karenin bütçesinden saymak, en azından kritik compute için. Geri verme bloğunu (600-609) gerçekten kullanılan kareye bağlamak.

---

## 6. DOĞRULANMAMIŞ İHTİMALLER ve görsel eşleme

### 6.1 Doğrulanmamış ihtimaller
- **U-01:** `MIMALLOC_PURGE_DELAY=0` serbest bırakılan sayfaları hemen geri veriyor; yeniden kullanımda sayfa hatası olabilir (1,27M blok, büyük `Vec` çalkantısı). Varsayılan değerle A/B ve karede sayfa hatası ölçümü.
- **U-02:** `VICTORY_WC_NO_BACK=1` yüzünden write-combined belleğe ≥64 KB GPU yazımları başlık belleğine dönmüyor. `copy_memory`'nin CPU yedeği (`list.rs`~1655-1670) bayat bayt okuyabilir.
- **U-03:** Bindless R9G9B9E5 takma ad görünümleri yalnız bir kez kopyalanıyor olabilir (`texture::alias` yalnız `readable()` içinden, `draw.rs:5842`). Her kare compute ile yazılan ışık buffer'ları donabilir.
- **U-04:** `Shadow::writing` (`shadow.rs:4132-4166`) `mapped` denetimi yapmıyor. Bir BAR penceresine shader yazımı bildirilirse CPU GPU_UPLOAD belleğini okur. Bugün logda "0 ranges" görünüyor, yani şu an olmuyor.
- **U-05:** Başlık çizimleri ile host çizimleri arasındaki karede ~796'lık fark açıklanamadı.
- **U-06:** `FILE_PHYSICAL=1` ile dosya destekli ve commit edilmiş bölümlerin `OpenExistingHeapFromFileMapping` ile açılıp açılamayacağı denenmemiş. Probe yalnız sayfa dosyası bölümlerini denemiş. Açılabiliyorsa sıfır kopya seçenekleri genişler (§9).

### 6.2 Bu daldaki commit'lerin değerlendirmesi
| Commit | Konu | Değerlendirme |
|---|---|---|
| `defc1a28` | texture kopya doğrulaması | **Zararlı, doğrulanmış** (V-01) |
| `4a622a1f` | fiziksel/VRAM baskı tanıma | **Zararlı, güçlü** (V-02) |
| `ccf66aa1` | kayıt kabul sınırı | **Zararlı, doğrulanmış duraksama** (V-03) |
| `da5c92a4` | #98 bekleme bütçesi | Doğru ama riskli (H-11) |
| `15a5dc4c` | #81 karantina | Doğru; bilinmeyen nedende "retry" seçilmiş (upstream "crash"), belge yorumu yanlış yerde (`known.rs:284-291`) |
| `43457a12`, `8b7e00f1` | foxhound eşdeğerleri | Eşdeğer, sorun bulunmadı |
| `f4f5ab8d`, `56bc4214`, `48421e4d`, `cba89607`, `e689eb1d`, `11e7ae94` | bellek/residency | Zararlı bir şey bulunmadı (`11e7ae94` yalnız 16 GB katmanını etkiliyor) |
| `1a7c6d8d` | dosya aynaları | Opt-in ve kullanılmıyor (`file_mirror_mb=0`) |

### 6.3 Shader çevirici, eksik metotlar, FSR/FG, DirectStorage (S-bulguları)
**Çeviri kapsamı sorun değil.** Hazırlık logu: "25709 shaders in the cache, 195 do not translate". 195'inin tamamı aynı nedenle başarısız: "a container without a vertex, pixel, compute or mesh program", yani yalnız tessellation/geometry aşaması içeren konteynerler. Çalışma sırasında bunlar yüzünden düşen çizim yok. Görüntü hataları kapsamdan değil, bilinçli yaklaşıklıklardan ve çalışma zamanı politikasından geliyor.

**S-01 — `ClearUnorderedAccessViewUint` (komut listesi slotu 0x1a8) sessizce hiçbir şey yapmıyor** (DOĞRULANMIŞ no-op · Yüksek · Güven yüksek)
- **Konum:** `crates/victory-gpu/src/list.rs` `METHODS` (2474-2526) içinde slot 53 yok; `list/thin.rs` `MINE` içinde de yok; `object.rs` `missing` (330-346) void bir metottan E_NOTIMPL döndürüyor.
- **Neden bu metot:** Konsol tablosu, descriptor heap'lerden itibaren PC tablosunun tam 4 slot önünden gidiyor (ClearDSV 51, ClearRTV 52 → PC 47/48). Yani slot 53 = PC 49 = ClearUnorderedAccessViewUint.
- **Kanıt:**
  - `method not implemented object="command list" slot=0x1a8 caller="+0x72f4"` uyarısı, oyunun FSR4 geçişini (`FFX_FSR4_SPD_AUTOEXPOSURE_PASS`) kurmasından hemen sonra loglanıyor (denetimi yürüten tarafından normal koşuda görüldü).
  - Bu uyarı `FSR_PC=0` olan koşularda var, fsr-only koşusunda yok.
  - Yani oyunun kendi FSR arka ucunun UAV temizlikleri (sayaçlar, pozlama, geçmiş sıfırlama) hiç yapılmıyor.
- **Etki (GÜÇLÜ HİPOTEZ):** ekran görüntülerindeki yağlı boya gibi lekeli zamansal çıktı ve pozlama sorunları.
- **Çözüm:** Bu metodu ve ClearUAVFloat'ı (slot 54) host'un kendi `ClearUnorderedAccessViewUint`'i ile uygulamak. Altyapı zaten var: `descriptor/host.rs:6283` bu çağrıyı yapıyor.

**S-02 — Shader döngüleri sınırlanıyor; pixel shader'da piksel atılıyor** (DOĞRULANMIŞ kod · Yüksek · Güven orta)
- **Konum:** `crates/victory-shader/src/emit/lower.rs` döngü sayacı 13571-13583, `abort_block` 13596-13609.
- **Sınırlar:** pixel shader'da 128 (`1 << 7`, satır 13579), vertex/mesh'te 256, compute'ta 4096 (13581).
- **Sınıra ulaşan şerit:** pixel shader'da `discard` edilir; vertex ve compute'ta yalnız döner, yani çıktılar ve UAV yazımları hiç yapılmaz.
- **Ayar yalnız tanılama build'inde:** release'te `loop_limit()` (`emit/mod.rs:143`) `VICTORY_SHADER_LOOP_LIMIT`'i yok sayıyor; ortam değişkenini yalnız `diagnostics` özelliği okuyor. `VICTORY_CONSTANT_TRIPS=1` yalnız sabit tur sayılı döngüler için sınırı kaldırıyor ve ayarlarda yok.
- **Etki (GÜÇLÜ HİPOTEZ, çalışma zamanı sayacı yok):** 128 turu aşan, veriye bağlı pixel döngülerinde (ışık listeleri, ray march, sis, decal) delik oluşur ve hedefte ne varsa o görünür, çoğu zaman siyah. Compute sınırı BVH builder için de önemli olabilir.
- **Çözüm:**
  - `abort_block`'a tanılama UAV sayacı eklemek.
  - Pixel sınırını ~4096'ya çıkarmak (korunan askıda kalma vakası ~10^6 turluk döngülerdi).
  - Doğrulandıktan sonra `CONSTANT_TRIPS`'i varsayılan açmak.
  - Compute'ta yazımları atlamak yerine nötr değer yazmak.

**S-03 — Pixel shader dışındaki örtük LOD örneklemeleri hep mip 0 okuyor** (DOĞRULANMIŞ · Orta · Güven yüksek)
- **Konum:** `lower.rs` `image()` 12260-12274: `sampleLevel … f32(0)`. Kodun yorumuna göre 730 compute programını etkiliyor; "aralarında G-buffer resolve'ları ve gökyüzü" var.
- **Etki:** aliasing, titreme, fazla texture bant genişliği.
- **Çözüm:** SM 6.6 compute türevleri (RDNA3 destekliyor); konsolun quad şerit sırası eşlenmeli.

**S-04 — Bazı sample/gather/image varyantları desteklenmiyor ya da yaklaşık** (DOĞRULANMIŞ kod · Orta genel / bu oyun için Düşük)
- **Konum:** `lower.rs` `image()`: opcode tablosu 12013-12029; MSAA ve küp load 11784; küp dizisi 12558.
- **Desteklenmeyenler:** `image_gather4_c*` (PCF), `image_sample_c_l/_c_b/_c_d/_c_o/_c_lz_o`, `image_sample_d_o/_b_o`, pixel dışında `image_sample_c`, örtük LOD'lu `image_gather4`, MSAA boyut 6/7.
  - Bu oyunda tüm gerçek programlar çevrildiği için kullanılmıyorlar.
- **Yaklaşıklar:**
  - küp dizileri düz küp gibi işleniyor (dilim atılıyor, yüz > 5 ise +X'e düşüyor);
  - `gather4_l` sampler'ı yok sayan dört texel load ile yapılıyor;
  - açık gradyanlı küp örneklemesinde anizotropi yok.
  - Bunlar sessizce çevriliyor; bu oyun için etkisi DOĞRULANMAMIŞ.
- **Çözüm:** `textureGatherCmp` ile `gather4_c`; küp dizisi desteği (TextureCubeArray, dilim = yüz >> 3).

**S-05 — Diğer şeritler arası ve bellek yaklaşıklıkları** (DOĞRULANMAMIŞ İHTİMAL · Düşük–Orta)
- LDS sınır dışı okumaları konsolda 0 döner, yazımları atılır; burada adresler aralıkta varsayılıyor (`lower.rs:5818`).
- Etkin olmayan şeritten `ds_bpermute` konsolda 0 döner, burada host değeri (`lower.rs:5785`).
- Statik sampler'larda özel kenarlık rengi saydam siyaha dönüyor (`emit/sampler.rs:79-81`). Beyaz kenarlıklı bir gölge sampler'ı, gölge haritası dışını karartır.
- Float MODE register'ı modellenmiyor (`s_setreg*` yok sayılıyor, 6343-6349); RDNA3 donanım semantiği konsolla aynı olduğu için etkisi düşük.
- DWORD hizalaması varsayılan kapalı (`VICTORY_VMEM_ALIGN4`).

**S-06 — Wave boyutu ve yeni `trips.rs` kodu RDNA3'te doğru** (DOĞRULANMIŞ)
- Cihaz 32/64 şerit bildiriyor. Şerit okuyan compute programları konsolun `WaveSize`'ını alıyor (`lower.rs`~1985-2125), yani konsolun wave64 programları birebir çalışıyor.
- Yaklaşık split-wave yedekleri (`emit/mod.rs:650-740`) yalnız host en fazla 32 şerit desteklediğinde devreye giriyor.
- `trips.rs` ve yeni `lower.rs` kodunda mantık hatası bulunamadı; opt-in ve shader cache anahtarına dahil (`b3d11e40`).

**S-07 — Pipeline deserialize metotları E_NOTIMPL** (DOĞRULANMIŞ · Düşük görsel / Orta yükleme süresi)
- **Konum:** `crates/victory-gpu/src/device.rs` `unknown_pipeline<0x1c8 | 0x218>` (349-404), tablo girdileri 543/546 (DeserializeGraphics/ComputePipelineStateX).
- **Kanıt:** Sayaçlar 8192 (graphics) ve 2048 (compute) değerine ulaşıyor. Oyun "DeserializeComputePipelineStateX FAILED hr=0x80004001 … falling back to NewBE" yazıp normal oluşturmaya geçiyor. Her pipeline iki kez kuruluyor.

**S-08 — Diğer eksik, yok sayılan ya da kısmi metotlar** (DOĞRULANMIŞ · Düşük)
- **Kısmi:**
  - pipeline `sync` yalnız global UAV bariyerine dönüşüyor (`list.rs`~1773-1800);
  - dolaylı argümanlı `DispatchMeshX` düşürülüyor;
  - root değiştiren imzalı ExecuteIndirect düşürülüyor (logda 2 imza, karede ~1 düşüş);
  - `driver_hint` hep 0 döndürüyor.
- **Tasarım gereği yok sayılan:** variable-rate shading (0x3e0; tam hızda gölgelendirme yapılıyor, yalnız GPU maliyeti), pixel shader derinlik sırası (0x248), 0x470.
- **Uygulanmamış ve çağrılan:** pipeline-state slotu 0x58 (FSR arka ucu bir kez çağırıyor), kuyruk slotu 0xb8 (SuspendX, yalnız çıkışta).
- **Hiç çağrılmayanlar:** ClearState, CopyTiles, ExecuteBundle, SetPredication, DiscardResource.

**S-09 — Daha küçük derinlik hedefi olan çizimler atlanıyor** (DOĞRULANMIŞ · Orta)
- **Konum:** `draw.rs:1880-1893`. Log: "ignoring … smaller depth target; depth-dependent draws are skipped depth_size=(1280,720) color_sizes=[(1920,1080)]"; başlangıçtan beri 310 çizim.
- **Çözüm:** yine de bağlamak ve viewport/scissor'ı küçük boyuta kırpmak.

**S-10 — FG koşuları neden oynanış karesi üretmiyor** (DOĞRULANMIŞ konum · Kritik FG için)
- **"FG-only":** kare üretimi yalnız host FSR seçiliyken yükleniyor (`crates/victory-hle/src/modules/fidelityfx.rs` `use_host_dir` 236-266; `framegen.rs:769` host upscale girdisi yoksa kapatıyor). O koşu da 34 s sonra 4 çizim/karede bitiyor.
- **FSR + FG:** proxy swap chain oluşturulurken çöküyor (`framegen.rs` `Presentation::create`, `Context::create(SWAPCHAIN_CREATE)` 572; çağıran `host.rs` `presenter()` 11877-11950).
  - Loglarda "right before the swap chain is made" var; "proxy swap chain" ya da "right after" yok.
  - ~1 s sonra oyunun çökme raporlayıcısı "Game Init, Frame 0" diyor.
  - Dump'lar: `VIctory-Test\data\7952987A\temp\f1beb1cd-….dmp` ve `36df6d6f-….dmp`.
  - Kök neden DOĞRULANMAMIŞ.
- **Ölçüm notu:** `host/panel.rs:693` FG açıkken üretilmiş FPS'i gösteriyor. Native değerler 1% low, ms, frames CSV ve log satırlarında. Paneldeki "GPU" değeri ölçülmüş GPU süresi değil, kare süresi eksi kartın boşta kaldığı süre.
- **Çözüm:** Dump'ları incelemek; proxy'yi başlık thread'leri kuyruğu kullanmadan önce ya da ayrı bir kuyrukta oluşturmak; native ve gösterilen FPS'i yan yana göstermek.

**S-11 — Host FSR 4.1.2 bu RDNA3 kartında koşuyu GPU'ya bağlı yapıyor** (GÜÇLÜ HİPOTEZ · Yüksek)
- Normal koşu (oyunun kendi FSR'ı, emüle) 10,8 FPS / medyan 71 ms; kart ~%50 meşgul.
- FSR-only koşusu (host FSR 4.1.2) 4,2 FPS / medyan 170 ms; kart %94–98 meşgul, CPU kartı 43–66 ms bekliyor.
- **Not:** FSR koşusu diag build'le alındı (P-02) ve VRAM bütçesi 8,69 GB'a düşmüştü. Karşılaştırma bu yüzden kirli.
- **Ek:** Launcher RDNA3'te FSR 3 seçiyor (`VIctory.ps1`: FSR 4 yalnız RDNA4, aksi halde `VICTORY_FSR_VERSION=3`). Oysa bu koşunun logu "selected PC upscaler 4.1.2 *, want_3=false" diyor. Yani koşu launcher'ın RDNA3 eşlemesi dışında başlatılmış; FSR 4 (ML) RDNA3'te desteklenen yol değil.
- **Ek:** FSR'a verilen kaynak tanımları host texture'larla uyuşmuyor. Derinlik R32_FLOAT olarak tanımlanıyor ama host'ta R32G8X24_TYPELESS; çıktı R9G9B9E5 ama host'ta R11G11B10. DOĞRULANMAMIŞ İHTİMAL.
- **Çözüm:** RDNA3'te `VICTORY_FSR_VERSION=3` A/B'si; `ffxDispatch` çevresine GPU zaman damgaları.

**S-12 — DirectStorage işi başlık thread'leri dışında ama tamamen CPU'da** (DOĞRULANMIŞ · Orta)
- **Konum:** `crates/victory-hle/src/modules/dstorage.rs`: işçi havuzu 634-643 (logda `workers=12`), `work()` 779-806, `execute()` 1380-1437.
- **Nasıl çalışıyor:**
  - zlib zlib-rs ile, BCPack CPU'da çözülüyor (`victory-formats/src/bcpack.rs`); GPU decompression yok.
  - Staging 32 MB ile sınırlı; başlık thread'leri yalnız kuyruk dolunca bloklanıyor.
- **Kare başı maliyetin büyüğü DirectStorage'da değil, `victory-gpu` hazırlığında:** kare satırlarında 57–212 MB başlık belleği kopyası, 17–242 MB CPU detile/hash işi.
- **Aşırı abonelik (GÜÇLÜ HİPOTEZ):** 12 çözme işçisi + 6 thin + 3 land + 3 pipeline + başlık thread'leri, 6 çekirdek / 12 thread'lik bir CPU'da.
- **Çözüm:** oynanışta çözme işçilerini 4–6 ile sınırlamak (A/B); detile ve değişim tespitini GPU'ya taşımak.

**S-13 — Mesh shader çıktı sayıları hep bildirilen en büyük değer** (DOĞRULANMIŞ · Orta, GPU zamanı)
- **Konum:** `lower.rs:5450`: `setMeshOutputCounts(max_vertices, max_primitives)`. Her primitif slotu önce dejenere üçgen olarak yazılıyor. Logda ~1.150 mesh pipeline var.
- **Etki:** Konsolun sıfıra cull edeceği gruplar host'ta primitive assembly ve attribute maliyeti yaratıyor.
- **Diğer AMD maliyetleri:** 4M descriptor'lık doğrudan indeksli heap; skalarizasyon döngüsüne derlenen non-uniform indeksleme; her root descriptor DATA_VOLATILE.
- **Çözüm:** programın gerçek çıktı sayılarını geçirmek.

### 6.4 Ekran görüntüsü → olası kök neden
11-30 tarihli, regresyon öncesi bir ekran görüntüsünde de karanlık ve yatay lekeler var. Yani bu artefaktlar yalnız V-01'den kaynaklanmıyor.

| Ekran görüntüsü | Görünen | Olası nedenler |
|---|---|---|
| dark-texture-artifact | İç mekân çok karanlık, pencere çubuklarında gren/dither, düz ışık | V-14 + H-07 (AMBIENT=0.75, sabit gürültü, örtme yok) + V-01 (pozlama geri okuması) |
| face-lighting | Patlayan parlaklık ve bloom, poster/duvarlarda yatay lekeler | V-01, S-01 (FSR/pozlama UAV temizlikleri yapılmıyor), V-14 (gökyüzü probe yansımaları / probe çöpü), H-08, 3 FPS'te zamansal filtreler |
| gameplay-texture-shadow | Duvar üstünde siyah bloklu lekeler, sırtta koyu leke, turuncu ışık lekeleri, kapı kasasında gürültülü hale | V-14/H-07 probe çöpü; V-09, V-15, V-16, V-01, V-13 (yanlış/null texture, düşen kopyalar); S-02 (döngü sınırında atılan pikseller); H-07 sızıntı ve hale |
| interior-exterior-shadows | Pencereden görünen dış mekân bulanık, iç mekân karanlık | H-07 + V-14; V-10/V-21 düşük mip'ler; H-08; 2 FPS'te ghosting |

---

## 7. Faydasız veya zararlı olabilecek yamalar ve varsayılanlar
| Öğe | Sınıf | Neden |
|---|---|---|
| `defc1a28` | Zararlı, doğrulanmış | Tüm geri okumalar ve ≥4096 kopya düşüyor (V-01) |
| `4a622a1f` | Zararlı, güçlü | Boşuna temizlik döngüsü, kalıcı baskı seviyesi (V-02) |
| `ccf66aa1` | Zararlı, doğrulanmış | Cap 2'de 4 ms kabul beklemesi, ≥28,7 s duraksama (V-03) |
| `da5c92a4` | Riskli | Kritik compute'ta sıfır bekleme (H-11) |
| `VICTORY_AMBIENT*` (0,75 / 1,5 / 1,0) | Maskeleme | Kök neden V-14; kendisi artefakt üretiyor (H-07) |
| `VICTORY_KEEP_SHOWN=2` | Zararlı (güçlü) | Başka kaynağın texture'ını gösteriyor (V-15) |
| `VICTORY_TEXTURE_MAX=1024` (High dahil) | Gizli kalite düşürme | V-21 |
| `TEXTURE_KEEP_PERCENT=60` / `ROOM_PERCENT=75` | Çelişkili | Kalıcı ret ve kalıcı tahliye (V-09) |
| `VICTORY_SKIP_PIPELINES=240cb516…` RDNA3'te | Faydasız / zararlı | RDNA4 kalkanı; saç gölgesi düşüyor (V-20) |
| `VICTORY_PORT_ALL=1`, `PORT_CONSTANTS=1`, `PORT_CBV=1` | Ölçülmemiş | 788 MB kilitli RAM; başka fork'ta reddedilmiş (V-22) |
| `VICTORY_CARD_AWAKE=1` | Ölçümü yanıltıyor | GPU yüzdesini şişiriyor (P-03) |
| `MIMALLOC_PURGE_DELAY=0` | Doğrulanmamış | U-01 |
| `VICTORY_TEXTURE_QUEUE_EVICT=1` (Extra) | Ölçülmemiş | A/B yok |
| `VICTORY_WINDOW_KB=512` | Kısmen etkisiz | Uzunluksuz istekler hâlâ 4 MiB (V-07) |
| Son 103 commit'in toplamı | Kazanç kanıtlanmamış | Normal koşularda 11,36 → 10,66 FPS; aynı exe ile A/B yok (P-01, P-05) |

---

## 8. Referans repolar

### 8.1 Erişim durumu
| Repo | Durum |
|---|---|
| lobomfz/VIctory-xmem | Açık. HEAD `f7f0360`. #93, #100, #81, #98, #51 tamamen okundu; hepsi 2026-12-01'de yerel olarak birleştirilmiş, resmi inceleme yok. |
| readmet3xt-lab/foxhound | Açık. HEAD `94c3c5f`, 71 commit. |
| eikkapine/victory-amd | **eikkapine/jaxe** olarak yeniden adlandırılmış; geçmiş tek commit'e sıkıştırılmış (`8a1a3ca`). `17460c9` sonrası yeni performans işi yok. |
| trustno1-coder/VIctory-NVIDIA | **HTTP 451 (DMCA)**, erişilmedi. Bazı commit'leri foxhound içinde GPL port olarak geliyor. |
| ZigZagBoi1/ScarlettPort | **HTTP 451 (DMCA)**, erişilmedi. |

### 8.2 xmem PR'ları
**#93 — "Stop reading title memory on the card with the CPU"**
- **İddia:** RX 7900 XTX + i7-13700K, Linux + yamalı RADV, 960p'de 11,0 → 35,8 FPS; copy_ms 122 → 11.
- **Neden hızlandı:**
  - xmem, özel bir RADV eklentisiyle (`VK_STRUCTURE_TYPE_MEMORY_ALIAS_INFO_RADV`, `buffer_alias_map`) sürücü belleğini başlığın CPU adreslerine eşliyor ve 64 KiB sayfaları RAM ile VRAM arasında taşıyor.
  - VRAM'deki sayfaları CPU, BAR üzerinden önbelleksiz okuyor (~100 MB/s); bu da 100–3.400 ms kareler üretiyordu.
  - #93 okunan sayfaları RAM'e geri taşıyor ve ≥32 KiB okumaları bir GPU kopyasıyla yapıyor (`pull.rs`).
- **Karıştırıcı etkenler:**
  - Commit mesajına göre "önce" koşusu da swap kullanıyordu (RAM sınırı 8,2 GiB, swap dolu).
  - RX 9060 XT yorumunda 15 → 27–42 FPS.
  - RX 9070 XT'de (tam BAR) kazanç yok, en kötü kare 25,4 → 9,2.
- **Bize uygunluk:** **Uygulanamaz.** Bizde başlık belleği sıradan host belleği (`xmem.rs:262-270`, `HOST_PROTECTION=0x1ff`, `xmem.rs:73`). `host.rs:10617` `read()` aynı fonksiyon, yalnız kart dalı eksik. Düzeltecek bir CPU-VRAM okuması yok.
  - Tek istisna tanılama amaçlı `VICTORY_REFRESH_CHECK=1` (`shadow.rs:4984-4999`).
  - `pull.rs` ve `safecopy` kalibrasyonu D3D12'de çalışır ama bugün işe yaramaz.

**#100 — pipeline cache yazımları diski beklemiyor**
- Linux ext4 + wineserver'a özgü (fsync, rename flush).
- Bizde fsync yok (tek `sync_all`: `xgamesave.rs:289`); kütüphane kaydı 60 s ve `STORE_LATER` zaten ayarlı.
- Kalan kısım: kütüphanenin patlama sırasında ve baskı altında serileştirilmesi (C-01) → foxhound'un `save_while_busy` / `SAVE_EVERY_PRESSURED` çözümü.

**#81 — warm karantinası:** `15a5dc4c` ile taşınmış (`known.rs:292` `ends_compiler`, 310 `quarantine_reason`, 318 `parse_bad_keys`; `warm.rs:142`; `make.rs:158`). Fark: bilinmeyen nedende bizde "retry", upstream'de "crash". Düşük risk.

**#98 — bayat kare bekleme bütçesini sıfırlamıyor:** `da5c92a4` ile birebir aynı (`make.rs:554-558`). Risk: H-11.

**#51 — xmem'in `FSR_HOST` anahtarı:** Bizde karşılığı `VICTORY_FSR_PC=1` (`apps/victory/src/run.rs:197-204`). HUD etiketi zaten gerçek bağlama göre (`host/panel.rs:644-660`).

### 8.3 Taşınmamış ve Windows'a uyarlanabilir optimizasyonlar (beklenen değere göre)
1. **foxhound — kütüphane kaydını patlama ve baskı sırasında kısıtlama** (foxhound'un `LIBRARY_SAVE_BUSY_S` anahtarı: 180 s, baskıda 600 s). Bizde: `library.rs:679/702`, `make.rs:835`. İşletim sisteminden bağımsız, düşük risk, orta güven.
2. **foxhound `5126fa3` — yazma hatası işleyicisi önce `VirtualQuery` yerine bir kez yeniden deniyor.** Bizde: `watch.rs:4184-4189`, 4270. Orta risk; önce faultbook ile ölçülmeli.
3. **foxhound `8ecf5ab` (VIctory-NVIDIA `a6567e07`'den) — görünüm belleği korumasını gönderim başına toplu yapmak.** Bizde: `watch.rs:2899` `guard()`; `PORT_GUARD` ile örtüşüyor (`watch.rs:1648`). Orta risk.
4. **foxhound `c0b6977` — N gönderilirken N+1'i hazırlamak** (foxhound'un `SUBMIT_SPLIT` anahtarı; i9-12900K + RTX 4090'da 53,1 → 50,5 ms). V-05'in küçük bir öncüsü; `host.rs`'de ~550 satır, yüksek risk.
5. **foxhound `1a286fe` — write watch'ı planlamayla paralel sormak.** Orta risk, düşük güven.
6. **foxhound `40b7f15` — tüm karşılaştırma/rehash aralıkları için tek dispatch.** Bizde: `shadow.rs:1076`, `host.rs:5668`. Yalnız GPU'ya bağlı durumda değerli.
7. **victory-amd `599d9ae`:** `scripts/play.ps1:33` (V-23).
8. **Doğruluk:** foxhound `86ed737` (foxhound'un `UNORDERED_NOW_KB` anahtarı: arazi sayfa tablosu texture'ı null görünüm olarak okunuyor); ses tarafı `dsp_convolve` eksik (victory-amd `7b291bf`).

Zaten var olanlar ya da uygulanamazlar:
- foxhound `47bd47b`/xmem `ce61ce3` (`pool.rs:197-218`), `c4a74c1` (`host.rs:3706`), `f00857a` (`shadow.rs:2021`), `effe3e3`/`b20c5ed` zaten var.
- foxhound `84ec8c4` ve `13f9b2a` bize uygulanamaz.

---

## 9. Windows'ta devam mı, başka bir bellek mimarisine geçiş mi?
**Öneri: Windows ve D3D12'de kalmak; başlık belleğinin GPU temsilini yeniden tasarlamak.**

Gerekçeler:
1. **Darboğazlarımız işletim sisteminden bağımsız.** Tek thread hazırlık (V-05), kendi baskı sezgilerimiz (V-02, V-03), buffer/pencere başına çift kopyalar (V-07, V-08, H-02) ve texture politikası (V-09) Linux'a da aynen taşınır.
2. **xmem'in kazancı bizim sorunumuz değil.** Kendi Linux bellek modelinin patolojisini düzeltiyor. O model yamalı bir Mesa'ya dayanıyor; son kullanıcıya dağıtılamaz. Kurulum kolaylığı kaybolur.
3. **D3D12 doğru tasarım için gereken her şeyi sunuyor.**

Hedef tasarım (önerilen yön, ölçülmedi):
- **Başlık GPU VA aralığını kapsayan tek bir reserved (tiled) buffer.** VRAM heap'leri tembel olarak tile-map edilir. Kirlenen 64 KiB sayfalar copy kuyruğunda yukarı gider.
  - Tüm başlık buffer'ları, pencereleri ve görünümleri bu buffer'ın takma adı olur: tekrar yok, adres çevirisi sabit bir ofset.
  - **Asla** `OpenExistingHeap*` ile açılmış heap'lere tile-map yapılmaz: cihaz kaldırılır (`inplace.rs` belgeliyor).
- **Sıfır kopya (in-place) ya da GPU_UPLOAD (ReBAR) yalnız iki durumda:** write-combined (0x400) bellek ve CPU'nun her kare yazdığı halkalar. Bunlar shader'ların okuduğu ama CPU'nun okumadığı veriler.
- **Residency:** `SetResidencyPriority` / `Evict` ve bütçe bildirimleri (V-06).
- **CPU aynası yok;** yalnız hem CPU'nun hem shader'ların yazdığı aralıklar için.
- **Gönderim:** paralel hazırlık + kısa sıralı gönderim (V-05); GPU sırasıyla karşılanan beklemeler CPU'ya hiç dönmez (H-04).

Linux deneyi: aynı makinede xmem'i denemek bilgi verir. Ama xmem'in performansı swap/RAM sınırına ve yamalı sürücüye çok duyarlı, bizim kodumuza da taşınamaz. Düşük öncelikli, yan bir deney olarak kalmalı; yatırım kararı ona bağlanmamalı.

---

## 10. En büyük performans kazanımını sağlayabilecek beş teknik değişiklik
Beklenen etki sırasıyla. Hiçbiri ölçülmedi; hepsi Faz 0 protokolüyle doğrulanmalı.

| # | Değişiklik | Hedeflenen kayıp | Risk | Dayanak |
|---|---|---|---|---|
| 1 | **Baskı ve temizlik döngüsünü düzeltmek:** geri çekilme tüm kaynaklara; proaktif temizlikte boşaltma/sıfırlama yok; temizlik kayıt thread'lerinden çıkarılır; acil durum gerçek allocation hatasına bağlanır; `ccf66aa1`'in cap-2 beklemesi geri alınır; sabit büyük sayfa dosyası | 2,6–8 FPS çöküşleri, liste yeniden kurma (7–28 ms/kare), ≥28,7 s kabul beklemesi | Düşük | V-02, V-03, V-04 |
| 2 | **Gönderimi paralel "hazırla" + kısa sıralı "gönder" olarak bölmek** (`submit_with`) | 48 ms/kare tek thread hazırlık (kritik yol) | Orta–Yüksek (sıralama, çitler) | V-05 |
| 3 | **RAM çift yerleşimini kaldırmak:** pencere tekrarını kaldırmak, VRAM öncelikli pencereler, canlı bütçeye göre sınırlar, yazılmayan kart buffer'larında CPU aynası yok, `SetResidencyPriority`/`Evict`/bütçe bildirimi; uzun vadede sayfa başına tek ayna (§9) | 3,3–5,1 GB sabitlenmiş RAM, 1,25 GB tekrar, ≤1 GB ayna, sayfa hataları (r = 0,77) | Orta (ara adımlar) / Yüksek (tam tasarım) | V-06, V-07, V-08, H-01, H-02, H-03 |
| 4 | **CPU gidiş-dönüşlerini kaldırmak:** GPU sırasıyla karşılanan çit beklemeleri; okunmayan aralıklar için 21 MB/kare geri kopyanın kaldırılması; `SUBMIT_FRAMES=2` ve `LATE_WAIT_LISTS=256` A/B'leri | ~23 ms/kare gönderim boşta bekleme, 27,8 ms Present beklemesi, 13–19 ms geri kopya | Orta | H-04, H-05, H-06 |
| 5 | **Liste çevirisinin kritik yolunu kısaltmak:** `heap_textures` aside thread'ine; ilk kullanım işleri çizim çevirisinden çıkar; geç compute politikası ve işçi önceliği; `HELPER_PRIORITY=1`/`WIDE_SPIN=0` A/B'leri | 23,7 ms/kare satır içi texture geçişi, 270 ms/kare CPU çevirisi, dünyaya girişte 2,7 s, 5 s'lik compute takılmaları | Orta | V-11, V-12, V-19, H-09 |

**Bunlardan bağımsız ve ilk yapılacak doğruluk düzeltmeleri** (performans değil, ama ölçümü de etkiler):
- V-01 (`as u32`, bir günlük iş);
- S-01 (`ClearUnorderedAccessViewUint` uygulanması, küçük iş);
- V-20 (RDNA4 kalkanını RDNA3'ten kaldırmak);
- V-21/V-09 (texture politikası);
- V-14 (BVH builder; büyük iş).

---

## 11. Stabil 30 native FPS ne kadar gerçekçi?
Kare bütçesi 33,3 ms. Bugünkü ölçümler (normal koşu, oynanış):

| Kalem | Bugün | 30 FPS için gereken |
|---|---|---|
| Ortalama kare | 79,0 ms (12,7 FPS), medyan 65,5 ms, p95 152 ms | ≤ 33,3 ms, p95 ≤ ~40 ms |
| `victory-submit` meşguliyeti | 56,3 ms (48 ms hazırlık) | < ~25 ms, yani paralel hazırlık şart (V-05) |
| Liste çevirisi CPU'su | 270 ms/kare (6 thread) | 12 thread'lik CPU'yu başlıkla paylaşırken < ~120 ms/kare |
| Present beklemesi | 27,8 ms | Kilit adımı kalkmalı (H-05) |
| GPU ana kuyruk dolu | ~35–37 ms (içinde bekleme olabilir) | < ~28 ms; PCIe okumaları (H-03) ve bariyerler (V-24) azalmalı |
| Takılma süresi | Toplamın %39–72'si | < %5; bellek baskısı kalkmalı (V-02, H-01) |
| Boş fiziksel RAM | 0,08–1,9 GB | Sürekli > 2–3 GB |

Değerlendirme:
- **Stabil 20 FPS (50 ms): gerçekçi.** Faz 1 (regresyonlar ve baskı döngüsü) ile Faz 2'nin (paralel hazırlık) birlikte yapılması gerekiyor.
  - Gerekçe: commit payı yüksek olan koşular zaten ~11–13 FPS bandında.
  - En iyi saniyelerde 53–60 ms kareler görülüyor ve bunlarda kritik yol neredeyse tamamen tek thread hazırlığı.
- **Stabil 30 FPS: teknik olarak mümkün, garanti değil.**
  - Faz 2 + Faz 3 (bellek mimarisi) birlikte gerekiyor: ayar ya da küçük düzeltmelerle ulaşılamaz.
  - 16 GB RAM en büyük risk. Oyun Series S profilinde bile 2,7 GB private + 4,7 GB fiziksel sayfa kullanıyor; motorun kendi payı ve GPU paylaşımlı belleği buna ekleniyor.
  - Dış mekân akışında ayrıca DirectStorage ve texture yolunun ölçülmesi gerekiyor.
- **45–60 FPS: bu mimari ve 6 çekirdekle gerçekçi değil.** Oyun konsolda 30 FPS hedefliyor; başlığın kendi kare hızı sınırı da hesaba katılmalı.

---

## 12. Önceliklendirilmiş yol haritası

### Faz 0 — Ölçüm disiplini (1–2 gün, kod riski yok) — **KRİTİK, diğer her şeyin ön şartı**
1. **Performans yalnız `--release` build ile ölçülür.** `diag` build yalnız tanılama içindir; kurulu exe'nin SHA'sı her koşuda kaydedilir.
2. **Sabit protokol:** aynı save, aynı rota, aynı süre (ör. 180 s), aynı ayarlar. Önce ısınma koşusu; ardından taban ve aday koşuları dönüşümlü, her biri en az 3 kez. `scripts/compare-benchmarks.ps1 -SameSettings` zaten var.
3. **Raporlanacaklar:** native FPS (FG kapalı); medyan, p95, p99; takılma süresi yüzdesi; boş fiziksel RAM; paylaşımlı GPU belleği; karede sayfa hatası; temizlik sayısı. FG ayrı raporlanır.
4. **Eksik sayaçlar:** gönderim hattının neden bloklandığı (Lists/Wait/Value), kayıt başı çeviri süresi histogramı, `VICTORY_PHASE2_PROFILE=1`.
5. **GPU tarafı için** bir kare Radeon GPU Profiler yakalaması.
6. `AGENTS.md`'yi bu fork'a göre düzeltmek (P-04). Sabit ve büyük sayfa dosyası.

### Faz 1 — Regresyonlar ve düşük riskli düzeltmeler (2–4 gün) — **KRİTİK**
Her madde ayrı commit, ayrı A/B:
1. **V-01:** `list.rs` 1238/1289/1430'da `as u32` + birim testi.
2. **V-02:** baskı geri çekilmesi tüm kaynaklara; proaktif temizlikte boşaltma/sıfırlama yok; temizlik süpürme thread'ine.
3. **V-03:** `ccf66aa1`'in cap-2 beklemesini geri almak.
4. **H-11:** kritik compute için #98 varyantı.
5. **S-01:** `ClearUnorderedAccessViewUint`/`Float` (slot 53/54) uygulanması; host karşılığı zaten var.
6. **Launcher düzeltmeleri:** V-20 (`SKIP_PIPELINES` yalnız RDNA4), V-21 (High'ta `TEXTURE_MAX=0`, 12 GB'ta en az 2048), V-09 (ROOM ≈ 90, KEEP ≥ ROOM+5), V-23 (`play.ps1`).
7. **Varsayılanların tek tek A/B'si:** `PORT_ALL`/`PORT_CONSTANTS`/`PORT_CBV`, `WINDOW_KB=4096`, `MIMALLOC_PURGE_DELAY` varsayılanı, `SUBMIT_FRAMES=2`, `LATE_WAIT_LISTS=256`, `HELPER_PRIORITY=1`, `WIDE_SPIN=0`, `CARD_AWAKE=0`, `TEXTURE_QUEUE_EVICT`, DirectStorage çözme işçileri 4–6 (S-12), RDNA3'te host FSR için `FSR_VERSION=3` (S-11).

### Faz 2 — CPU kritik yolu (1–3 hafta) — **MİMARİ, KRİTİK**
1. V-05: `submit_with` → paralel hazırlık ve kısa sıralı gönderim (önce profil).
2. H-04: GPU sırasıyla karşılanan çit beklemeleri.
3. V-12: `heap_textures` aside thread'ine.
4. V-11: ilk kullanım işlerini çizim çevirisinden çıkarmak.
5. V-19: geç compute politikası; başlangıcı dünyaya girişe bağlamak; işçi önceliği.
6. C-01: kütüphane kaydını kısıtlamak (foxhound); `warm` kütüphaneyi yazsın.

### Faz 3 — Bellek mimarisi (2–6 hafta) — **MİMARİ, KRİTİK**
1. V-06: `SetResidencyPriority`, `Evict`, bütçe değişim bildirimi; politikayı canlı bütçeyle yeniden hesaplamak.
2. V-08: VRAM öncelikli pencereler; sistem RAM'ine düşmeyi fiziksel RAM'e göre sınırlamak.
3. V-07 ve H-02: pencere tekrarını kaldırmak; yazılmayan kart buffer'larında CPU aynasını kaldırmak.
4. H-06: okunmayan aralıklar için geri kopyayı kaldırmak.
5. **Hedef tasarım (§9):** başlık GPU VA'sını kapsayan reserved buffer ve sayfa başına tek ayna. Önce prototip, sonra A/B. U-06'yı (dosya destekli bölümleri açma) denemek.
6. H-10: yazma takibinin maliyeti (foxhound `5126fa3`, `8ecf5ab`).

### Faz 4 — Görüntü doğruluğu (Faz 1'den sonra paralel yürüyebilir) — **YÜKSEK**
1. V-14: BVH builder'ı çalışır hale getirip varsayılan açmak; ardından `VICTORY_AMBIENT*` yamalarını kaldırmak (H-07).
2. V-13: hizasız ham görünümler.
3. V-17: kaçırılan descriptor yazıcıları ve uyarlanabilir yedek bütçe.
4. V-15 ve V-16: başka kaynağı tutmamak; her boyut için nötr yer tutucu.
5. V-10: mip geri yükseltme.
6. H-08: derinlik ikizi.
7. V-18: fiziksel sayfa düzeyinde yazma takibi.
8. U-03: takma ad görünümlerinin yenilenmesi.
9. S-02: döngü sınırı sayacı, pixel sınırının yükseltilmesi, `CONSTANT_TRIPS`.
10. S-03: compute türevleri.
11. S-09: küçük derinlik hedefli çizimleri kırpılmış viewport ile çizmek.
12. S-04 ve S-05: küp dizisi, `gather4_c`, kenarlık rengi, LDS/bpermute semantiği.
13. S-10: FG proxy swap chain çökmesi (dump analizi).

### Faz 5 — Sonra / kozmetik — **DÜŞÜK**
- V-24: enhanced barrier ve alt kaynak geçişleri (CPU yolu düzeldikten sonra anlamlı).
- FSR/FG doğrulaması (native ayrı raporlanarak).
- Log temizliği ve sürücü güncellemesinden sonra yeniden derleme uyarısı.
- foxhound `40b7f15` (yalnız GPU'ya bağlı olunca).
- S-13: mesh çıktı sayıları.
- S-07: deserialize metotları (yükleme süresi).
- S-08: variable-rate shading.
- Ses (`dsp_convolve`).
- README/AGENTS belgeleri.

**Kritik mimari sorunlar:** V-02, V-05, V-06/V-07/V-08 (bellek temsili), H-04, V-14.
**Kozmetik ya da sonra:** V-23, V-24, log ve belge düzeltmeleri.

---

## 13. Faz 1 uygulama durumu (2026-12-02)
Uygulananlar (hepsi birim testli, iki clippy kapısı, `victory-gpu` testleri, `xtask` testleri ve asset policy temiz). **Hiçbiri oyunda ölçülmedi**; kazanç, aşağıdaki A/B protokolüyle doğrulanmadan iddia edilmez.

| Bulgu | Değişiklik | Dosya |
|---|---|---|
| V-01 | `SubresourceIndex` union'ın alt 32 biti olarak okunuyor (`title_subresource`); üst bitleri dolu birim testi | `crates/victory-gpu/src/list.rs` |
| V-02 | Fiziksel RAM/VRAM kaynaklı baskıya da boşuna-temizlik geri çekilmesi (`OTHER_FUTILE_UNTIL_MS`, `soften_other`, `other_reclaim_futile`); proaktif temizlik havuzları sıfırlamıyor (yalnız OOM'da ve commit tabanının altında); kayıt thread'leri yalnız commit tabanının altında satır içi temizlik yapıyor | `crates/victory-gpu/src/host.rs` |
| V-03 | Cap 2'de kabul beklemesi kaldırıldı; cap 1'de (acil durum) 2 ms | `crates/victory-gpu/src/list/thin.rs` |
| H-11 | Bayat kareden gelen bekleyici yeni karenin bütçesinden harcıyor (`charged_frame`), çizimi düşürmüyor | `crates/victory-gpu/src/pipeline/make.rs` |
| S-01 (1. adım) | Slot 0x1a8/0x1b0 artık E_NOTIMPL döndürmüyor: UAV temizlikleri sayılıyor; her kaynak şeklinin ilki loglanıyor. **Temizliğin kendisi henüz yapılmıyor.** Gerçek uygulama thin kayıt yoluna yeni opcode, host heap bağlama ve dinamik slot gerektiriyor; GPU testi olmadan varsayılan yola konmadı. | `crates/victory-gpu/src/list.rs`, `list/thin.rs` |
| V-20 | `SKIP_PIPELINES` yalnız RDNA4'te | `release/VIctory.ps1` |
| V-21, V-09 | High: `TEXTURE_MAX=0`. Medium: `TEXTURE_MAX=2048`; room/keep/targets/pencere sınırları motorun 12 GB politikasına bırakıldı. Eski değerler için `texture1024` ve `medium-legacy-room` benchmark vakaları eklendi. | `release/VIctory.ps1`, `docs/RYZEN5600-RDNA3-BENCHMARK.md` |
| V-23 | `play.ps1` `VICTORY_FIDELITYFX_DIR`'ı korur | `scripts/play.ps1` |

Kalan Faz 1 maddeleri: S-01'in gerçek uygulaması; `copy_resource`'ta farklı host şekilleri için alt kaynak eşlemesi (V-01'in ikinci kısmı); varsayılanların A/B listesi (§12 Faz 1 madde 7).

**A/B protokolü (Faz 0):**
1. Taban exe: bu değişikliklerden önceki HEAD (`8b7e00f1`); aday exe: Faz 1 commit'leri. İkisi de aynı komutla, `RUSTFLAGS` olmadan `cargo build --release --offline --locked -p victory` (önceki release build de bayraksızdı).
2. Aynı save, aynı rota, aynı süre (`-BenchmarkDurationSeconds`), FG kapalı. Taban ve aday dönüşümlü, her biri en az 3 kez; ilk koşu ısınma sayılır.
3. Önce `-BenchmarkCase baseline` ile exe karşılaştırması. Ardından aday exe ile `texture1024` ve `medium-legacy-room` vakaları, yeni Medium varsayılanına karşı.
4. Karşılaştırılacaklar: oynanış karelerinde ortalama FPS, medyan/p95/p99, >100 ms karelerde geçen süre, "emergency GPU/commit reclaim finished" sayısı, heartbeat'teki `available_physical_mib`/`available_commit_mib`/`shared_mb`, "thin recording admission above pressure cap" sayısı, readback `made=Ok` sayısı, "unordered access clear not carried out" satırları.

### 13.1 İlk A/B sonuçları (2026-12-02, kısa seri)
Aynı sahne (her koşudan önce aynı save), `baseline` vakası, 330 s süreç ömrü. Pencere: ilk ≥1000 çizimli kareden 30 s sonra başlayıp koşu sonuna kadar. Arka planda ~10 GB'lık başka uygulamalar açıktı (Claude, Brave, Edge, ChatGPT, Steam…), iki exe için de aynı.

| Koşu | Exe | Ortalama FPS | Medyan ms | p99 ms | >100 ms süre | Geri okuma | Kabul beklemesi (log satırı) |
|---|---|---:|---:|---:|---:|---|---:|
| 1 | taban `8b7e00f1` | 12,53 | 66,7 | 338 | %28,8 | 0 OK / 16 hata | 96 |
| 2 | aday (Faz 1 + sayaç) | 15,31 | 48,4 | 320 | %29,8 | 17 OK / 0 hata | 0 |
| 3 | taban `8b7e00f1` | 13,73 | 62,6 | 276 | %30,4 | 0 OK / 16 hata | 102 |
| 4 | aday | — | — | — | — | — | — (koşu ~30 s sonra dışarıdan kapandı, sayılmadı) |

- Aday tek koşu, bu yüzden **kesin sonuç değil**. Medyan kare süresi tabanın iki koşusundan da belirgin düşük (48 ms; tabanda 63–67 ms). Takılma süresi değişmedi (~%30).
- Bu koşularda hiç acil temizlik olmadı (boş commit ≥5,5 GB); V-02 burada devreye girmedi. Farkın olası kaynağı V-03 (tabanda log satırı başına 1024, yani ~100 bin kabul beklemesi) ve V-01.
- Yeni sayaç, adayda oynanışta: gönderim thread'i karede ~37,8 ms çalışıyor. ~11,7 ms hat boş (oyun gönderim vermemiş; Present kilit adımı adayı), ~9,6 ms bellek değeri bekleniyor, ~4,2 ms liste çevirisi bekleniyor. Bölme yalnız hazırlığa değil bu beklemelere de bakmalı (`SUBMIT_FRAMES=2`, bellek değeri beklemeleri için GPU sırası kısayolu).
- `submit-profile`, `texture1024`, `medium-legacy-room` koşulmadı.

## Ek A — İstenen 20 inceleme alanının eşlemesi
| # | Alan | Bölüm / bulgular |
|---|---|---|
| 1 | CPU–GPU veri aktarımı, PCIe | V-05, V-08, H-03, H-06, §8.2 #93 |
| 2 | VRAM üzerinden CPU okumaları | Sıcak yolda yok (§8.2 #93; `xmem.rs:73`); risk U-04, `REFRESH_CHECK` |
| 3 | Gereksiz kopyalar | V-07, V-08, H-02, H-06 |
| 4 | RAM/VRAM residency | V-04, V-06, V-08, V-09, H-01 |
| 5 | Allocation, fragmentation, leak | V-02 (çalkantı), V-07 (3.170 pencere yeniden kuruldu), U-01; havuz blokları içinde 160–171 MB boş (`pool.rs` `pressure_spares`, yalnız boş bloklar bırakılıyor); sınırsız büyüyen bir leak bulunmadı |
| 6 | Texture streaming, mip, tahliye | V-09, V-10, V-21, V-16, V-18 |
| 7 | Shader çevirici doğruluğu | S-02, S-03, S-04, S-05, S-06 |
| 8 | Eksik GPU pipeline metotları | S-01, S-07, S-08, S-09; BVH builder V-14 |
| 9 | Descriptor / SRV / UAV / CBV | V-13, V-15, V-16, V-17 |
| 10 | Command list, kuyruk, çit, bariyer | V-05, H-04, H-05, V-24, V-02 (liste yeniden kurma) |
| 11 | Thread dağılımı, kilitler, deadlock | V-05, H-09; kilit döngüsü bulunamadı |
| 12 | Pipeline derleme ve cache yazımı | C-01, V-19, H-11 |
| 13 | DirectStorage ve açma | S-12 |
| 14 | Render target / derinlik / format | H-08; S-09; S-11 (FSR tanım uyuşmazlığı); D16S8→D24S8, R9G9B9E5 RT → RGBA16F ve ilgili kopyaların atlanması (`resource.rs` 255, 268-279); HTILE/DCC modellenmiyor ama zararsız |
| 15 | Işık, gölge, AO | V-14, H-07, V-01, H-08 |
| 16 | RDNA3'e özgü darboğazlar | V-20, H-03, S-06, S-11, S-13 |
| 17 | FSR ve FG | S-01, S-10, S-11; P-02 (FG koşuları diag build'le, oynanış karesi yok) |
| 18 | Launcher ayarlarının aktarımı | V-22, V-21, V-20, V-09, V-23 |
| 19 | Önceki yamaların regresyonları | §6.2, §7 |
| 20 | Referans repolarda taşınmamış optimizasyonlar | §8.3 |
