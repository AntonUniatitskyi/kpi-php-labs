#!/usr/bin/env bash
set -u
cd "$(dirname "$0")"
PORT="${PORT:-8090}"
BASE="http://127.0.0.1:$PORT"
API="$BASE/api.php?resource="
JAR=$(mktemp)
mkdir -p results
exec > >(tee "results/security_$(date +%Y%m%d_%H%M%S).log") 2>&1

step() { echo; echo "================ $* ================"; }
show() { echo "\$ $*"; "$@"; echo; }

php tools.php reset >/dev/null
php tools.php seed 20 >/dev/null
PHP_CLI_SERVER_WORKERS=4 php -S "127.0.0.1:$PORT" > results/server.log 2>&1 &
PID=$!
trap 'pkill -P $PID 2>/dev/null; kill $PID 2>/dev/null; rm -f "$JAR"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null --max-time 1 "$API"questions && break; sleep 0.2; done

TOKEN=$(curl -s -c "$JAR" "${API}csrf" | sed -E 's/.*"csrf_token":"([a-f0-9]+)".*/\1/')

step "1. SQL-ін'єкція: фільтр type"
echo "(звичайний фільтр)"
show bash -c "curl -s -G '${API}questions' --data-urlencode 'type=rating' | head -c 200"
echo "(payload ' OR '1'='1 -> очікуємо 400, а не весь список)"
show curl -s -i -G "${API}questions" --data-urlencode "type=' OR '1'='1"
echo "(payload '; DROP TABLE questions;-- -> 400)"
show curl -s -G "${API}questions" --data-urlencode "type='; DROP TABLE questions;--"

step "2. XSS: поле text (payload зберігається як дані, фронтенд виводить через textContent)"
show curl -s -b "$JAR" -X POST "${API}questions" -H "Content-Type: application/json" \
  -H "X-CSRF-Token: $TOKEN" -d '{"text":"<img src=x onerror=alert(1)>","type":"text"}'
echo "(відповідь API: Content-Type JSON + nosniff)"
show bash -c "curl -s -D - -o /dev/null '${API}questions' | grep -iE 'content-type|nosniff'"
echo "Перевірка в браузері: http://127.0.0.1:$PORT/index.html (безпечно) і ?unsafe=1 (alert спрацює)"

step "3. CSRF: додавання питання"
echo "(без токена -> 403)"
show curl -s -i -b "$JAR" -X POST "${API}questions" -H "Content-Type: application/json" -d '{"text":"x","type":"text"}'
echo "(хибний токен -> 403)"
show curl -s -i -b "$JAR" -X POST "${API}questions" -H "Content-Type: application/json" -H "X-CSRF-Token: deadbeef" -d '{"text":"x","type":"text"}'
echo "(форма з іншого сайту: без cookie сесії -> 403)"
show curl -s -i -X POST "${API}questions" -d "text=evil&type=text&csrf_token=$TOKEN"
echo "(правильний токен -> 201)"
show curl -s -i -b "$JAR" -X POST "${API}questions" -H "Content-Type: application/json" -H "X-CSRF-Token: $TOKEN" -d '{"text":"Легітимне питання","type":"text"}'

step "4. Валідація на сервері (в обхід HTML-форми)"
H=(-H "Content-Type: application/json" -H "X-CSRF-Token: $TOKEN")
show curl -s -b "$JAR" -X POST "${API}questions" "${H[@]}" -d '{"text":"","type":"text"}'
show curl -s -b "$JAR" -X POST "${API}questions" "${H[@]}" -d '{"type":"text"}'
show curl -s -b "$JAR" -X POST "${API}questions" "${H[@]}" -d '{"text":"abc","type":"hack"}'
show curl -s -b "$JAR" -X POST "${API}questions" "${H[@]}" -d '{"text":["a"],"type":"text"}'
show curl -s -b "$JAR" -X POST "${API}questions" "${H[@]}" -d '{broken json'

step "5. Повторне надсилання відповідей"
echo "(rating, значення поза діапазоном -> 400)"
show curl -s -b "$JAR" -X POST "${API}answers" "${H[@]}" -d '{"question_id":3,"answer_text":"9"}'
echo "(перша відповідь -> 201)"
show curl -s -b "$JAR" -X POST "${API}answers" "${H[@]}" -d '{"question_id":3,"answer_text":"4"}'
echo "(повтор тієї ж сесії -> 409)"
show curl -s -b "$JAR" -X POST "${API}answers" "${H[@]}" -d '{"question_id":3,"answer_text":"5"}'
echo "(обхід через нову сесію щоразу: 25 запитів -> після ліміту IP очікуємо 429)"
for i in $(seq 1 25); do
  J=$(mktemp)
  T=$(curl -s -c "$J" "${API}csrf" | sed -E 's/.*"csrf_token":"([a-f0-9]+)".*/\1/')
  curl -s -o /dev/null -w "%{http_code} " -b "$J" -X POST "${API}answers" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $T" -d '{"question_id":1,"answer_text":"спам"}'
  rm -f "$J"
done
echo

step "6. Помилки: жодних сирих винятків"
show curl -s -i "${API}questions&id=abc"
show curl -s -i "${API}nope"
echo "Готово"