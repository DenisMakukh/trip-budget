# Бюджет поездки: MVP (Группа 14)

Сервис для компании, которая едет в поездку: можно заранее разложить бюджет по категориям, вносить расходы в любой валюте (USD, UZS, TRY, EUR, RUB) и получить один итог в USD, кто кому сколько должен. Итог верный и тогда, когда один человек платил за всех. Уже сделанные переводы можно отметить, и они вычтутся из долгов.

- **Продукт:** https://denismakukh.github.io/trip-budget/
- **Панель метрик:** https://denismakukh.github.io/trip-budget/dashboard.html
- **Отчёт для сдачи ДЗ №2** (сценарий, схема данных, проверки, вклад, роль ИИ): [docs/REPORT.md](docs/REPORT.md)
- **Переводы между участниками** (отметить, что долг уже вернули): [docs/PAYMENTS.md](docs/PAYMENTS.md)

## Как устроено

| Часть | Технология | Файлы |
|---|---|---|
| Интерфейс | статический HTML + JS без сборки, GitHub Pages | `index.html`, `js/app.js`, `css/style.css` |
| Расчёты | чистые функции и юнит-тесты | `js/calc.js`, `tests/calc.test.mjs` |
| Данные и права | Supabase (PostgreSQL), RLS, функции `security definer` | `supabase/schema.sql` |
| Метрики | события в таблице `events`, функция `get_metrics` | `dashboard.html`, `js/dashboard.js` |

## Запуск у себя

1. Создать проект в Supabase и выполнить `supabase/schema.sql` в SQL Editor.
2. Вписать URL проекта и publishable-ключ в `js/config.js`.
3. Открыть `index.html` через любой статический сервер, например `python3 -m http.server`.

Тесты расчётов: `node --test tests/calc.test.mjs`.

Режим проверки сбоя сохранения: добавить `?simulateFail=1` к адресу, например `https://denismakukh.github.io/trip-budget/?simulateFail=1#/t/<токен>`.

## Деплой

GitHub Pages публикует сайт из ветки `gh-pages`. Разработка идёт в `main`: каждый пуш запускает GitHub Actions (`.github/workflows/deploy.yml`), который прогоняет юнит-тесты и, если они прошли, публикует `main` в `gh-pages`.
