<div align="center">
  <a href="https://note.shangjinyun.cn/">
    <img src="https://img.shangjinyun.cn/projects/thoughtecho/readme-banner-en.png" alt="ThoughtEcho - Yapay Zeka Destekli İlham Defteri" width="100%">
  </a>

  # ThoughtEcho (心迹)

  <p align="center">
    <b>📝 Kişisel Yapay Zeka Destekli İlham Defteriniz — Aklınıza geleni not alın, okuduğunuzu kırpın, gerisini yapay zekaya bırakın.</b><br>
    <b>Your Personal AI-Powered Inspiration Notebook — Jot it down, clip what you read, let AI sort out the rest.</b>
  </p>

  <p align="center">
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases/latest">
      <img src="https://img.shields.io/github/v/release/Shangjin-Xiao/ThoughtEcho?style=flat-square&color=3cb371" alt="Latest Release">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases">
      <img src="https://img.shields.io/github/downloads/Shangjin-Xiao/ThoughtEcho/total?style=flat-square&color=0078D7" alt="Total Downloads">
    </a>
    <a href="https://www.microsoft.com/store/apps/9NC7GDG6KFMC">
      <img src="https://img.shields.io/badge/Microsoft_Store-0078D7?style=flat-square&logo=windows&logoColor=white" alt="Microsoft Store">
    </a>
    <a href="https://play.google.com/store/apps/details?id=com.shangjin.thoughtecho">
      <img src="https://img.shields.io/badge/Google_Play-414141?style=flat-square&logo=google-play&logoColor=white" alt="Google Play">
    </a>
    <a href="https://flutter.dev/">
      <img src="https://img.shields.io/badge/Flutter-3.29+-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter 3.29+">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho">
      <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20Android%20%7C%20iOS-informational?style=flat-square" alt="Platform: Windows | Android | iOS">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/stargazers">
      <img src="https://img.shields.io/github/stars/Shangjin-Xiao/ThoughtEcho?style=flat-square&color=FFD700" alt="GitHub Stars">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/blob/main/LICENSE">
      <img src="https://img.shields.io/github/license/Shangjin-Xiao/ThoughtEcho?style=flat-square" alt="License: MIT">
    </a>
  </p>

  <p align="center">
    <a href="README.md"><b>English</b></a> •
    <a href="README_CN.md"><b>简体中文</b></a> •
    <a href="README.zh-Hant.md"><b>繁體中文</b></a> •
    <a href="README_JA.md"><b>日本語</b></a> •
    <a href="README_KO.md"><b>한국어</b></a> •
    <a href="README.tr.md"><b>Türkçe</b></a> •
    <a href="https://note.shangjinyun.cn/"><b>Resmi Web Sitesi</b></a> •
    <a href="docs/USER_MANUAL.md"><b>Kullanıcı Kılavuzu</b></a> •
    <a href="https://note.shangjinyun.cn/user-guide.html"><b>Web Rehberi</b></a>
  </p>

  <h3>📥 İndir</h3>
  <p align="center">
    <a href="https://www.microsoft.com/store/apps/9NC7GDG6KFMC"><img src="https://get.microsoft.com/images/en-us%20dark.svg" width="160" alt="Microsoft Store'dan Edinin"></a>
    &nbsp;&nbsp;&nbsp;
    <a href="https://play.google.com/store/apps/details?id=com.shangjin.thoughtecho"><img src="https://img.shields.io/badge/Google_Play-414141?style=for-the-badge&logo=google-play&logoColor=white" alt="Google Play'den edinin"></a>
    &nbsp;&nbsp;&nbsp;
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases/latest"><img src="https://img.shields.io/badge/Android_APK-3DDC84?style=for-the-badge&logo=android&logoColor=white" alt="Android APK"></a>
  </p>

  <p><sub>Windows: Microsoft Store üzerinden önerilir (otomatik güncelleme) · Android: Google Play üzerinden önerilir (otomatik güncelleme), veya <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases/latest">GitHub Releases</a> üzerinden 64-bit APK indirin</sub></p>
  <p><sub>🌍 <b>Yerelleştirme:</b> <b>English</b>, <b>简体中文</b>, <b>繁體中文</b>, <b>日本語</b> ve <b>한국어</b> için tam destek (Almanca, İspanyolca, Fransızca devam ediyor)</sub></p>

</div>

---

> **ThoughtEcho**, gelip geçici düşünceleri yakalamak, okuma alıntılarını düzenlemek ve daha derin yaratıcı potansiyelin kilidini açmak için tasarlanmış zarif, yerel öncelikli, yapay zeka destekli bir çapraz platform ilham ve alıntı defteridir.

---

## 🌟 Neden ThoughtEcho?

- 🔒 **Yerel Öncelikli ve Gizlilik**: SQLite ve SharedPreferences ile yerel olarak saklanan %100 veri sahipliği; API anahtarları ve kimlik bilgileri `flutter_secure_storage` aracılığıyla şifrelenir. Hassas notlar gizlenebilir ve biyometrik kimlik doğrulama (Parmak İzi / Face ID) ile korunabilir. Takip yok, zorunlu bulut kilidi yok.
- 💡 **Thoughter Yapay Zeka Ajanı ve Uzun Süreli Bellek**: Çok sağlayıcılı yapay zeka mimarisi (OpenAI, DeepSeek, Ollama, Gemini, Claude, OpenRouter, SiliconFlow vb.). Yazma kişiliğinizi anlayan, oturumlar arası uzun süreli belleğe sahip otonom bir Thoughter ajanı içerir.
- ✍️ **Zengin Multimedya ve Bağlam Yakalama**: Multimedya ekleriyle (görseller, ses, video) Quill zengin biçimlendirme. Coğrafi kodlama konumunu, hava durumunu ve günün saatine göre ilham bağlamını otomatik olarak yakalar.
- 📊 **Dönemsel İçgörüler ve Kart Oluşturma**: Otomatik haftalık ve aylık yansıma içgörüleri, yıllık inceleme raporları, düşünme kalıbı analizi ve tek tıkla yapay zeka alıntı paylaşım kartı oluşturma.
- 🔄 **Sıfır Yapılandırmalı Çoklu Cihaz Senkronizasyonu**: Yüksek hızlı LocalSend LAN doğrudan senkronizasyonu (mDNS keşfi ve şifreli aktarım) artı esnek WebDAV bulut yedekleme ve geri yükleme.
- 🎨 **Sanatsal Temalar ve Tipografi**: Özel okuma tipografisiyle imza niteliğinde el yapımı "Kağıt ve Mürekkep" (Paper & Ink) ve "Sade" (Plain) stilleri, ayrıca dinamik Material 3 renk paletleri.

<br>

## ✨ Mevcut Özellikler

<div align="center">
  <table>
    <tr>
      <td align="center" width="33%"><b>✍️ Zengin Metin Notları</b><br>Quill zengin biçimlendirme, multimedya ekleri (görseller/ses/video), düz ve zengin ikili depolama</td>
      <td align="center" width="33%"><b>✨ Thoughter Yapay Zeka Ajanı</b><br>Ajan araç çağırma, özel uzun süreli bellek veritabanı, etkileşimli yaratıcı asistan</td>
      <td align="center" width="33%"><b>📊 İçgörüler ve Raporlar</b><br>Yapay zeka dönemsel içgörüleri, yıllık inceleme raporları, yaratıcı ritim ve yazma eğilimi analizi</td>
    </tr>
    <tr>
      <td align="center"><b>🏷️ Etiketler ve Arama</b><br>Çoklu etiket filtreleri, akıllı sıralama, hızlı yerel SQLite tam metin araması</td>
      <td align="center"><b>🎯 Yapay Zeka Kart Oluşturma</b><br>Notları sanatsal şablonlarla güzel, özelleştirilebilir paylaşılabilir kartlara dönüştürün</td>
      <td align="center"><b>📦 Medya ve Yedekleme Merkezi</b><br>Büyük dosyalar için akışlı parçalı işleme, tam ZIP içe/dışa aktarma, artımlı senkronizasyon</td>
    </tr>
    <tr>
      <td align="center"><b>🌍 Bağlam Algılama</b><br>Konumu, hava durumunu ve günün saatine göre ilham bağlamını otomatik yakalar</td>
      <td align="center"><b>🙈 Gizlilik Koruması</b><br>Gizli etiketler + biyometrik (Parmak İzi / Face ID / Windows Hello) kilit açma</td>
      <td align="center"><b>💾 Otomatik Taslak Kaydetme</b><br>Anında çökme kurtarma ile gerçek zamanlı taslak otomatik kaydetme; hiçbir düşünceyi kaybetmeyin</td>
    </tr>
    <tr>
      <td align="center"><b>⚡ Hızlı Yakalama</b><br>Akıllı pano izleyici, günlük alıntılar (Hitokoto / ZenQuotes vb.), yapay zeka yazma istemleri</td>
      <td align="center"><b>🎨 El Yapımı Temalar</b><br>Paper & Ink, Plain ve Material 3 dinamik renk belirteçleri</td>
      <td align="center"><b>🔄 Çoklu Cihaz Senkronizasyonu</b><br>LocalSend LAN yüksek hızlı doğrudan aktarım + WebDAV bulut yedekleme ve geri yükleme</td>
    </tr>
  </table>
</div>

## 📸 Uygulama Ekran Görüntüleri

### Temel Özellikler
| Ana Sayfa | Not Listesi |
|:---:|:---:|
| ![Ana Sayfa](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/home_page.jpg) | ![Not Listesi](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/note_list_view.jpg) |

### Düzenleme ve Yapay Zeka Özellikleri
| Zengin Metin Düzenleyici | Yapay Zeka Soru-Cevap Sohbeti |
|:---:|:---:|
| ![Zengin Metin Düzenleyici](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/note_full_editor_page.jpg) | ![Yapay Zeka Soru-Cevap Sohbeti](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/note_qa_chat_page.jpg) |

### İçgörüler ve Raporlar
| İçgörü Analizi | Dönem Raporu |
|:---:|:---:|
| ![İçgörü Analizi](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/insights_page.jpg) | ![Dönem Raporu](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/period_report.jpg) |

### Ayarlar ve Yönetim
| Tema Ayarları | Yapay Zeka Sağlayıcı Ayarları | Günlük Alıntı Ayarları |
|:---:|:---:|:---:|
| ![Tema Ayarları](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/theme_settings_page.jpg) | ![Yapay Zeka Sağlayıcı Ayarları](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/ai_settings_page.jpg) | ![Günlük Alıntı Ayarları](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/hitokoto_settings_page.jpg) |

| Tercihler | Akıllı İtme Ayarları |
|:---:|:---:|
| ![Tercihler](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/preferences_detail_page.jpg) | ![Akıllı İtme](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/smart_push_settings_page.jpg) |

### Depolama ve Yedekleme
| WebDAV Bulut Senkronizasyonu | Geri Dönüşüm Kutusu |
|:---:|:---:|
| ![WebDAV Senkronizasyonu](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/webdav_sync_page.jpg) | ![Geri Dönüşüm Kutusu](https://img.shangjinyun.cn/projects/thoughtecho/l10n/en/recycle_bin_page.jpg) |

## 🛠️ Teknoloji Yığını

<div align="center">
  <table>
    <tr>
      <td align="center"><b>Çerçeve</b></td>
      <td>Flutter (Dart) - Modern tepkisel çapraz platform çerçeve</td>
    </tr>
    <tr>
      <td align="center"><b>Durum Yönetimi</b></td>
      <td>Provider, GetIt - Tepkisel orkestrasyon ve bağımlılık enjeksiyonu</td>
    </tr>
    <tr>
      <td align="center"><b>Yerel Veritabanı</b></td>
      <td>sqflite (Mobil) ve sqflite_common_ffi (Masaüstü SQLite FFI)</td>
    </tr>
    <tr>
      <td align="center"><b>Zengin Metin Motoru</b></td>
      <td>flutter_quill - Görseller, ses ve video yerleştirmeleriyle zengin tipografi</td>
    </tr>
    <tr>
      <td align="center"><b>Yapay Zeka Mimarisi</b></td>
      <td>OpenAI uyumlu protokol mimarisi (Ön ayarlar: Ollama, OpenAI, DeepSeek, Gemini, Claude, OpenRouter, SiliconFlow)</td>
    </tr>
    <tr>
      <td align="center"><b>Depolama ve Güvenlik</b></td>
      <td>SQLite + SharedPreferences (Yerel depolama ve tercihler) + flutter_secure_storage (Şifreli API anahtarları)</td>
    </tr>
    <tr>
      <td align="center"><b>Çoklu Cihaz Senkronizasyonu</b></td>
      <td>LocalSend (LAN mDNS keşfi ve şifreli TLS aktarımı) + WebDAV bulut senkronizasyonu</td>
    </tr>
    <tr>
      <td align="center"><b>Medya İşleme</b></td>
      <td>Büyük dosyalar için akışlı parçalı işleme, akıllı önbellekleme, sıkıştırma</td>
    </tr>
    <tr>
      <td align="center"><b>Desteklenen Platformlar</b></td>
      <td>Windows, Android, iOS (Web desteklenmez)</td>
    </tr>
  </table>
</div>

## 🚀 Hızlı Başlangıç

1. **Ön Koşullar**

   Flutter 3.29+ ve Dart 3.5+ sürümlerinin kurulu olduğundan emin olun. Ortamınızı doğrulamak için `flutter doctor` komutunu çalıştırın:
   ```bash
   flutter doctor
   ```

2. **Depoyu Klonlayın**
   ```bash
   git clone https://github.com/Shangjin-Xiao/ThoughtEcho.git
   cd ThoughtEcho
   ```

3. **Bağımlılıkları Yükleyin**
   ```bash
   flutter pub get
   ```

4. **Uygulamayı Çalıştırın**
   ```bash
   flutter run
   ```

5. **Yapay Zeka Hizmetlerini Yapılandırın (İsteğe Bağlı)**

   **Settings → AI Settings** (Ayarlar → Yapay Zekâ Ayarları) bölümüne gidin, bir yapay zeka sağlayıcısı ön ayarı seçin (örn. DeepSeek, Ollama, OpenAI), API Anahtarınızı yapıştırın ve Yapay Zeka Soru-Cevap, Thoughter ajanı ve dönemsel içgörüleri kullanmaya başlayın.

## 🗺️ Geliştirme Yol Haritası

<div align="center">
  <table>
    <tr>
      <th>Tamamlananlar ✅</th>
      <th>Uzun Vadeli 💡</th>
    </tr>
    <tr>
      <td>
        • Multimedya (görseller, ses, video) içeren zengin metin düzenleyici<br>
        • OpenAI uyumlu çoklu yapay zeka sağlayıcı mimarisi<br>
        • Özel uzun süreli belleğe sahip Thoughter yapay zeka ajanı<br>
        • Paper & Ink / Plain / Material 3 imza tema belirteçleri<br>
        • Özelleştirilebilir paylaşım şablonlarıyla yapay zeka kart oluşturma<br>
        • Büyük dosya akışı ve tam ZIP yedekleme/geri yükleme<br>
        • LocalSend LAN doğrudan aktarımı ve WebDAV bulut senkronizasyonu<br>
        • Akıllı coğrafi kodlama araması ve otomatik hava durumu kaydı<br>
        • Akıllı pano algılama ve başlangıçta hızlı yakalama<br>
        • Dönemsel akıllı içgörüler ve yıllık raporlar<br>
        • Biyometrik (Parmak İzi/Face ID) korumalı gizli notlar<br>
        • Gerçek zamanlı otomatik kaydedilen taslaklar ve çökme kurtarma<br>
        • Çok dilli destek (Tam EN/ZH/JA/KO; EN'ye geri dönüş)<br>
        • Windows masaüstü uygulaması (MSIX kurulum dosyası)<br>
        • iOS platform desteği ve CI derleme hattı<br>
        • Canlı tema önizlemeli uygulama içi Sürüm Notları sayfası
      </td>
      <td>
        <b>🔥 Akıllı Giriş Yükseltmeleri</b><br>
        • Yapay zeka doğal dil anlamsal araması<br>
        • Sesten metne hızlı yakalama<br>
        • Kamera OCR metin tanıma<br>
        • Yapay zekâ ile otomatik yazar ve kaynak çıkarımı<br><br>
        <b>🌍 Kullanıcı Deneyimi ve Bilgi</b><br>
        • Etkileşimli defter temaları ve özel kağıt dokuları<br>
        • Bilgi grafiği bağlama ve konu kümeleme<br>
        • Harita konum seçici ve bellek ayak izleri<br><br>
        <b>✨ Cihaz İçi Yapay Zeka Keşfi</b><br>
        • Cihaz içi hafif çevrimdışı LLM çıkarımı<br>
        • Yerel çevrimdışı OCR ve çevrimdışı konuşmadan metne<br>
        • Daha fazla üçüncü taraf not içe/dışa aktarma biçimi
      </td>
    </tr>
  </table>
</div>

> 📝 Derinlemesine teknik dokümantasyon için [Proje Genel Bakışı](docs/project-overview.md) ve [Kullanıcı Kılavuzu](docs/USER_MANUAL.md) belgelerine bakın.

## 🤝 Nasıl Katkıda Bulunulur?

Her türlü katkıyı bekliyoruz! Nasıl dahil olabileceğiniz aşağıda açıklanmıştır:

1. **Sorunları veya Önerileri Bildirin**: [GitHub Issues](https://github.com/Shangjin-Xiao/ThoughtEcho/issues) üzerinde bir sorun açın
2. **Yerelleştirmeye Yardımcı Olun 🌍**:
   - Çeviri dizelerini (Almanca, İspanyolca, Fransızca vb.) tamamlamaya ve iyileştirmeye yardımcı olun
   - Mevcut çevirileri (İngilizce, Çince, Japonca, Korece) gözden geçirin ve geliştirin
3. **Kod Katkısında Bulunun**:
   - Depoyu çatallayın (fork) ve `feature/YourFeature` veya `fix/YourBugFix` dalı oluşturun
   - Kodunuzun analiz ve testlerden geçtiğinden emin olun
   - Değişikliklerin net bir açıklamasıyla bir Pull Request açın
4. **Duyurun**: Depoya yıldız ⭐ verin ve ThoughtEcho'yu başkalarıyla paylaşın!

## 📄 Lisans

Bu proje [MIT Lisansı](LICENSE) altında lisanslanmıştır — kullanmakta, değiştirmekte ve dağıtmakta özgürsünüz.

## 🙏 Teşekkürler

Aşağıdaki açık kaynak projelere ve hizmet sağlayıcılara teşekkürler:
- [Flutter](https://flutter.dev/) - Çapraz platform kullanıcı arayüzü çerçevesi
- [LocalSend](https://github.com/localsend/localsend) - Yerel ağ senkronizasyon protokolü
- [Sentry](https://sentry.io/) - Uygulama çökme ve yapılandırılmış günlük izleme
- [Hitokoto](https://hitokoto.cn/) - Çince günlük alıntı sağlayıcısı
- [ZenQuotes](https://zenquotes.io/) - İngilizce günlük alıntı sağlayıcısı
- [API Ninjas Quotes API](https://api-ninjas.com/api/quotes) - Kategori tabanlı alıntı sağlayıcısı
- [Meigen Oshieruyo](https://meigen.doodlenote.net/) - Japonca günlük alıntı sağlayıcısı
- [Korean Advice](https://korean-advice-open-api.vercel.app/) - Korece günlük alıntı sağlayıcısı
- [Open-Meteo](https://open-meteo.com/) - Hava durumu veri hizmeti
- [OpenStreetMap Nominatim](https://nominatim.openstreetmap.org/) - Coğrafi kodlama hizmeti
