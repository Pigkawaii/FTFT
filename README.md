# FTFT — File To File Transmission

Gửi file trực tiếp giữa các thiết bị ở gần nhau, không cần Internet. Chạm nút "TAP to share", chọn file và gửi.

## Tính năng
- Gửi file giữa hai máy Android qua Nearby Connections, không cần Internet
- Gửi cho máy chưa cài app bằng mã QR (điểm phát Wi-Fi tạm và trang tải trên trình duyệt)
- Gửi từ điện thoại lên máy tính Windows
- iPhone: gửi qua AirDrop hoặc mã QR cùng mạng
- Tự lưu ảnh/video vào Thư viện, file khác vào Download

## Cài đặt
**Android:** tải `FTFT.apk` ở mục Releases, cho phép cài từ nguồn không rõ, mở file và cài đặt. Cấp quyền Vị trí, Bluetooth, Thiết bị Wi-Fi lân cận khi được hỏi.

**Windows:** tải `FTFT-windows.zip` ở mục Releases, giải nén toàn bộ thư mục rồi chạy `FTFT.exe`. Nếu Windows hiện cảnh báo SmartScreen, chọn "More info" rồi "Run anyway" (app chưa được ký số).

## Cách dùng
1. Mở FTFT trên cả hai thiết bị (đặt tên thiết bị khi được hỏi).
2. Bấm "TAP to share" và chọn file.
3. Chọn người nhận ở gần, hoặc "Gửi bằng mã QR" nếu người nhận chưa cài app, hoặc "Gửi tới máy tính (Windows)".
4. Người nhận kiểm tra file ở Thư viện hoặc thư mục Download (trên Windows: Downloads\FTFT).

## Chạy từ mã nguồn
Cần Flutter. Chạy `flutter pub get`, rồi `flutter run`.

## Giấy phép
MIT (xem file LICENSE)
