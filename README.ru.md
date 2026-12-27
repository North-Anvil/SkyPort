<p align="center"><img src="icon.png" width="128" alt="Значок SkyPort"></p>
<h1 align="center">SkyPort</h1>
<p align="center">Нативный SFTP- и FTPS-клиент для macOS в духе WinSCP, написан на SwiftUI.</p>
<p align="center"><a href="README.md">English</a> · <b>Русский</b></p>

> **Версия 1.0.** Основной проверенный режим — SFTP. FTPS экспериментальный. Делайте копии важных данных.

![Главное окно](docs/screenshots/main.png)
![Connection](docs/screenshots/connect.png)
![Settings](docs/screenshots/settings.png)

## Возможности
- Две панели (Mac и сервер), назад / вперёд / вверх, ввод пути вручную
- SFTP по паролю или SSH-ключу; FTPS с проверкой сертификата
- Перетаскивание между панелями и из Finder
- Открытие и правка файлов сервера в любой программе с загрузкой после сохранения
- Синхронизация папок в одну сторону (сравнивает только имя и размер)
- Права доступа, переименование, новая папка, удаление с подтверждением
- Пароли в Связке ключей; отпечаток ключа при первом подключении по SFTP
- Панель состояния с журналом передач

## Сборка
Нужны Mac на чипе Apple, macOS 14+ и Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/USERNAME/SkyPort.git
cd SkyPort
bash build.sh
```

## Ограничения
Нет обычного FTP, SCP, WebDAV и S3, паузы и процента внутри файла. Имена с `* ? [ ]` по SFTP можно только переименовать.
FTPS не читает списки файлов в формате Windows (IIS).

## Участие
Сообщения об ошибках и pull request приветствуются. Не публикуйте в issues пароли, ключи и адреса серверов.

SkyPort — независимый проект, не связанный с WinSCP. Лицензия: [MIT](LICENSE).
