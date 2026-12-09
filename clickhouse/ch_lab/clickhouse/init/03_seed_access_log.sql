insert into observability.access_log
select
    now() - toIntervalSecond(number),
    ['web-01','web-02','web-03'][(number % 3) + 1],
    ['GET','POST','PUT','DELETE'][(number % 4) + 1],
    concat('/api/v1/resource/', toString(number % 1000)),
    [200,200,200,404,500,301][(number % 6) + 1],
    toUInt32(rand() % 100000),
    toUInt32(rand() % 2000),
    ['RU','US','DE','FR','BR'][(number % 5) + 1],
    'Mozilla/5.0 (lab)'
from numbers(1000000);