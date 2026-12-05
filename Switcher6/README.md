# Switcher6 (iOS 6 / armv7)

Tweak đa nhiệm & cử chỉ **iPhone X** phong cách **Liquid Glass** dành riêng cho **iPhone 4S chạy iOS 6**, đồng bộ với `LiquidGlassDock6` và `LiquidGlassFolders6`.

## Tính năng
- **Thanh Home Bar trắng mờ** ở cạnh dưới màn hình (nằm gọn dưới `LiquidGlassDock6`, tự ẩn ở màn hình khóa, không chiếm vùng bàn phím hay nút góc).
- **Vuốt nhanh từ thanh Home Bar lên**: thu nhỏ app theo ngón tay và đóng mượt về Home Screen (thay nút Home vật lý).
- **Vuốt từ thanh Home Bar lên và giữ nhẹ** (hoặc **bấm 2 lần nút Home**): mở màn hình đa nhiệm dạng **thẻ xem trước (cards) Liquid Glass** xếp ngang trên nền mờ `vImage` 60 FPS.
- **Vuốt thẻ lên trên**: tắt hẳn (kill) ứng dụng đó; bấm nút kính mờ **Clear All** ở dưới để đóng toàn bộ app.
- **Vuốt ngang trái/phải trên thanh Home Bar**: chuyển nhanh trực tiếp giữa các ứng dụng gần đây.

## Lưu ý trước khi cài
- Nên gỡ **Auxo** và **Zephyr** trước khi cài `Switcher6` để tránh xung đột cử chỉ / đa nhiệm và tiết kiệm RAM trên iPhone 4S.

## Build tự động ra `.deb` trên GitHub Actions
1. Tạo 1 repo mới trên GitHub (ví dụ `Switcher6`).
2. Đẩy toàn bộ các file trong thư mục `Switcher6/` (gồm cả `.github/workflows/main.yml`) lên nhánh `main`.
3. Vào tab **Actions** → tải Artifact **`Switcher6-deb`** → cài `.deb` trên iPhone 4S bằng iFile/Filza rồi **Respring**.
