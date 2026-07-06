# 🚀 n8n Otomatik Kurulum
[n8n](https://n8n.io) kurulumu ve yapılandırması tamamen otomatik olarak alan adı, SSL sertifikası ve özel veritabanı ile yapılır — kullanıcının herhangi bir manuel ayar yapmasına gerek yoktur.
> Kullanıcının n8n ile çalışmaya başlamak için yalnızca bir **URL**'ye ihtiyacı vardır; URL'ye girin, kayıt olun ve kullanmaya başlayın.
---
## ✨ Özellikler
### 🌐 Kullanıcının alan adı satın almasına gerek yok
n8n servis adresi, sunucu IP'sine göre `sslip.io` kullanılarak otomatik olarak oluşturulur:
```
https://n8n.SERVER-IP.sslip.io
```
Örneğin sunucu IP'si `1.2.3.4` ise:
```
https://n8n.1-2-3-4.sslip.io
```
---
### 🔒 Let's Encrypt ile otomatik SSL
Kullanıcının SSL'i manuel olarak etkinleştirmesine gerek kalmadan **Let's Encrypt** sertifikası otomatik olarak etkinleştirilir.
---
### 🔁 Otomatik SSL sertifikası yenileme
SSL sertifikası, süresi dolmadan önce otomatik olarak **yenilenir**; kullanıcı müdahalesi gerekmez.
