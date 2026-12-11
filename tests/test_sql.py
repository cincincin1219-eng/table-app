"""資料庫函式測試：在本機 Postgres 模擬 Supabase 執行 supabase/schema.sql。

需要本機有 Postgres，預設略過；要跑的話：TABLE_SQL_TESTS=1 pytest tests/test_sql.py
"""
import os
import subprocess
import uuid
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
pytestmark = pytest.mark.skipif(os.environ.get("TABLE_SQL_TESTS") != "1", reason="需要本機 Postgres")
DB = "table_test"


def psql(sql: str, db: str = DB) -> str:
    r = subprocess.run(["su", "postgres", "-c", f"psql -X -q -v ON_ERROR_STOP=1 -At -d {db}"],
                       input=sql, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip())
    return r.stdout.strip()


def as_user(uid, sql: str) -> str:
    return psql(f"set role authenticated; set request.jwt.claim.sub = '{uid}';\n{sql}")


@pytest.fixture(scope="module")
def db():
    psql(f"drop database if exists {DB}; create database {DB};", db="postgres")
    psql((ROOT / "tests" / "sql" / "supabase_stub.sql").read_text())
    schema = (ROOT / "supabase" / "schema.sql").read_text()
    psql(schema)
    psql(schema)                                   # 可以重複執行
    users = {}
    for name in ["an", "yu", "leo", "max"]:            # 匿名登入：沒有信箱
        uid = str(uuid.uuid4())
        psql(f"insert into auth.users (id) values ('{uid}');")
        users[name] = uid
    yield users


def test_anyone_can_join_without_email(db):
    uid = str(uuid.uuid4())
    psql(f"insert into auth.users (id, email) values ('{uid}', 'someone@gmail.com');")   # 有信箱也沒關係
    assert '"circle" : "台大"' in as_user(uid, "select setup_profile('路人', '')::text;")
    with pytest.raises(RuntimeError, match="NAME_REQUIRED"):
        as_user(uid, "select setup_profile('   ', '');")


def test_profile_and_direct_table_access_denied(db):
    out = as_user(db["an"], "select setup_profile('安安', '資工系')::text;")
    assert '"display_name" : "安安"' in out and '"circle" : "台大"' in out
    as_user(db["yu"], "select setup_profile('小魚', '資工系');")
    as_user(db["leo"], "select setup_profile('Leo', '經濟系');")
    with pytest.raises(RuntimeError, match="permission denied"):
        as_user(db["an"], "select * from profiles;")
    with pytest.raises(RuntimeError, match="permission denied"):
        psql("set role anon; select me();")


def test_no_profile_cannot_act(db):
    with pytest.raises(RuntimeError, match="NO_PROFILE"):
        as_user(db["max"], "select boost('r1', '店', '公館');")


def test_boost_once_per_day_and_leaderboard(db):
    assert as_user(db["an"], "select boost('osm1', '巷尾麵舖', '公館')->>'new';") == "true"
    assert as_user(db["an"], "select boost('osm1', '巷尾麵舖', '公館')->>'new';") == "false"
    as_user(db["yu"], "select boost('osm1', '巷尾麵舖', '公館');")
    as_user(db["yu"], "select boost('osm2', '冬至食堂', '校內');")
    rows = as_user(db["leo"], "select restaurant_name, score, boosters from leaderboard(7, 10);").splitlines()
    assert rows[0] == "巷尾麵舖|2|2" and rows[1] == "冬至食堂|1|1"
    assert as_user(db["an"], "select my_boosts_today();") == "{osm1}"


def test_post_feed_cheer(db):
    with pytest.raises(RuntimeError, match="BAD_PHOTO_PATH"):
        as_user(db["an"], f"select share_post('osm1', '巷尾麵舖', '公館', '清湯', '{{}}', '{db['yu']}/x.jpg');")
    pid = as_user(db["an"], f"select share_post('osm1', '巷尾麵舖', '公館', '清湯很好喝', array['宵夜'], '{db['an']}/a.jpg');")
    assert as_user(db["yu"], f"select toggle_cheer({pid});") == "t"
    assert as_user(db["leo"], f"select toggle_cheer({pid});") == "t"
    assert as_user(db["leo"], f"select toggle_cheer({pid});") == "f"
    feed = as_user(db["an"], "select verb, actor_name, note, cheer_names, mine from feed(20);").splitlines()
    assert feed[0] == "post|安安|清湯很好喝|{小魚}|t"
    assert any(line.startswith("boost|小魚") for line in feed)


def test_meetups_join_capacity_and_shared_points(db):
    mid = as_user(db["an"], "select create_meetup('osm1', '巷尾麵舖', '公館', now() + interval '1 day', 2, '一起吃宵夜');")
    rows = as_user(db["yu"], "select host_name, member_names, joined, shared_places, same_dept from open_meetups();")
    assert rows.splitlines()[0] == "安安|{安安}|f|{巷尾麵舖}|1"
    assert as_user(db["yu"], f"select join_meetup({mid})->>'ok';") == "true"
    assert as_user(db["leo"], f"select join_meetup({mid})->>'reason';") == "人數已滿"
    assert as_user(db["leo"], f"select count(*) from meetup_members_of({mid});") == "0"   # 不是成員看不到名單
    assert as_user(db["yu"], f"select string_agg(display_name, ',') from meetup_members_of({mid});") == "安安,小魚"
    with pytest.raises(RuntimeError, match="BAD_TIME"):
        as_user(db["an"], "select create_meetup('', '店', '', now() - interval '1 day', 4, '', false);")


def test_radar_expires_and_host_leave_cancels(db):
    rid = as_user(db["leo"], "select create_meetup('osm9', '大狗麵線', '公館', null, 3, '12:10 求飯友', true);")
    assert "大狗麵線" in as_user(db["an"], "select restaurant_name from open_meetups() where kind = 'radar';")
    psql(f"update meetups set expires_at = now() - interval '1 minute' where id = {rid};")
    assert as_user(db["an"], "select count(*) from open_meetups() where kind = 'radar';") == "0"
    assert as_user(db["an"], "select count(*) from feed(50) where verb = 'radar';") == "0"
    mid = as_user(db["leo"], "select create_meetup('osm3', '三川拉麵', '公館', now() + interval '2 hours', 4, '');")
    as_user(db["leo"], f"select leave_meetup({mid});")
    assert as_user(db["an"], f"select count(*) from open_meetups() where id = {mid};") == "0"


def test_block_hides_and_prevents_join(db):
    mid = as_user(db["leo"], "select create_meetup('osm4', '劉記川味牛肉麵', '公館', now() + interval '3 hours', 6, '');")
    as_user(db["an"], f"select block_user('{db['leo']}');")
    assert as_user(db["an"], f"select count(*) from open_meetups() where id = {mid};") == "0"
    assert as_user(db["an"], f"select join_meetup({mid})->>'reason';") == "無法加入這個飯局"
    assert as_user(db["an"], f"select count(*) from feed(50) where actor_id = '{db['leo']}';") == "0"
    as_user(db["an"], f"select report('user', '{db['leo']}', '測試');")
    assert psql("select count(*) from reports;") == "1"


def test_title_and_delete_my_data(db):
    out = as_user(db["yu"], "select set_title('芋頭派守護神', 'taro')->>'title';")
    assert out == "芋頭派守護神"
    as_user(db["yu"], "select delete_my_data();")
    assert as_user(db["yu"], "select me() is null;") == "t"
    assert psql(f"select count(*) from boosts where user_id = '{db['yu']}';") == "0"


def new_user(name):
    uid = str(uuid.uuid4())
    psql(f"insert into auth.users (id) values ('{uid}');")
    as_user(uid, f"select setup_profile('{name}', '');")
    return uid


def test_friends_by_link_and_friends_only_meetups(db):
    db["yu"], db["max"], db["leo"] = new_user("小魚"), new_user("Max"), new_user("Leo")
    code = as_user(db["yu"], "select my_friend_code();")
    assert len(code) == 8 and as_user(db["yu"], "select my_friend_code();") == code      # 固定不變
    assert as_user(db["yu"], f"select add_friend_by_code('{code}')->>'reason';") == "這是你自己的好友連結"
    assert as_user(db["max"], "select add_friend_by_code('NOPE1234')->>'ok';") == "false"
    out = as_user(db["max"], f"select add_friend_by_code('{code.lower()}')::text;")      # 大小寫都可以
    assert '"ok" : true' in out and "小魚" in out
    assert as_user(db["yu"], "select string_agg(display_name, ',') from my_friends();") == "Max"

    mid = as_user(db["yu"], "select create_meetup('osm7', '築本屋', '公館', now() + interval '1 day', 4, '', false, true);")
    assert as_user(db["max"], f"select friends_only, host_is_friend from open_meetups() where id = {mid};") == "t|t"
    assert as_user(db["leo"], f"select count(*) from open_meetups() where id = {mid};") == "0"   # 不是好友看不到
    assert as_user(db["leo"], f"select join_meetup({mid})->>'reason';") == "這是好友限定的飯局"
    assert as_user(db["max"], f"select join_meetup({mid})->>'ok';") == "true"
    assert as_user(db["leo"], f"select count(*) from feed(50) where ref_id = {mid};") == "0"     # 不上校園動態


def test_friend_request_only_after_eating_together(db):
    assert as_user(db["leo"], f"select request_friend('{db['max']}')->>'reason';") == "一起吃過飯局才能加好友"
    mid = as_user(db["leo"], "select create_meetup('osm8', '好呷拉麵', '公館', now() + interval '1 day', 4, '');")
    as_user(db["max"], f"select join_meetup({mid});")
    assert as_user(db["leo"], f"select request_friend('{db['max']}')->>'reason';") == "已送出邀請"
    assert as_user(db["max"], "select display_name from friend_requests_to_me();") == "Leo"
    as_user(db["max"], f"select respond_friend('{db['leo']}', true);")
    assert as_user(db["leo"], "select count(*) from my_friends();") == "1"
    assert as_user(db["max"], "select count(*) from friend_requests_to_me();") == "0"
    as_user(db["max"], f"select block_user('{db['leo']}');")                          # 封鎖 = 解除好友
    assert as_user(db["leo"], "select count(*) from my_friends();") == "0"


def test_private_meetup_invites_and_schedule(db):
    host, yu, max_, leo = new_user("主揪"), new_user("小魚"), new_user("Max"), new_user("Leo")
    code = as_user(host, "select my_friend_code();")
    as_user(yu, f"select add_friend_by_code('{code}');")
    as_user(max_, f"select add_friend_by_code('{code}');")
    mid = as_user(host, "select create_meetup('osm9', '小飯館兒', '公館', now() + interval '1 day', 4, '', false, false, true);")

    # 私人飯局：沒被邀請的好友也看不到、加不進去
    assert as_user(yu, f"select count(*) from open_meetups() where id = {mid};") == "0"
    assert "私人飯局" in as_user(yu, f"select join_meetup({mid})->>'reason';")
    # 點名邀請：只能邀好友（Leo 不是好友，不算）
    assert as_user(host, f"select invite_friends({mid}, array['{yu}', '{max_}', '{leo}']::uuid[]);") == "2"
    assert as_user(yu, f"select my_role from my_schedule() where id = {mid};") == "invited"
    assert as_user(yu, f"select invited from open_meetups() where id = {mid};") == "t"
    assert as_user(yu, f"select respond_invite({mid}, true)->>'ok';") == "true"
    assert as_user(yu, f"select my_role from my_schedule() where id = {mid};") == "joined"
    assert as_user(max_, f"select respond_invite({mid}, false)->>'reason';") == "已婉拒"
    assert as_user(max_, f"select count(*) from my_schedule() where id = {mid};") == "0"
    row = as_user(host, f"select my_role, invited_count, declined_count, array_length(member_names, 1) from my_schedule() where id = {mid};")
    assert row == "host|0|1|2"
    statuses = as_user(host, f"select string_agg(display_name || ':' || status, ',' order by display_name) from meetup_invites_of({mid});")
    assert statuses == "Max:declined,小魚:accepted"

    # 邀請連結：不是好友的 Leo 也能用連結加入
    link = as_user(yu, f"select meetup_invite_code({mid});")
    assert len(link) == 10
    out = as_user(leo, f"select join_by_invite_code('{link.lower()}')::text;")
    assert '"ok": true' in out and "小飯館兒" in out
    assert as_user(leo, f"select my_role from my_schedule() where id = {mid};") == "joined"
    assert as_user(leo, "select join_by_invite_code('XXXXXXXXXX')->>'reason';") == "這個飯局連結無效"
    # 不上校園動態
    assert as_user(leo, f"select count(*) from feed(50) where ref_id = {mid};") == "0"
    # 主揪取消 → 行程裡顯示已取消
    as_user(host, f"select leave_meetup({mid});")
    assert as_user(yu, f"select status from my_schedule() where id = {mid};") == "cancelled"


def test_profiles_visibility_and_similarity(db):
    a, b, c = new_user("阿明"), new_user("阿華"), new_user("路人")
    as_user(b, f"select add_friend_by_code('{as_user(a, 'select my_friend_code();')}');")
    # 多張照片＋花費＋步行
    as_user(a, f"select share_post('osm1', '築本屋', '公館', '好吃', array['一人食','自訂標籤'], "
               f"'{a}/1.jpg', array['{a}/2.jpg','{a}/3.jpg'], 160, 6);")
    as_user(a, "select share_post('osm2', '好呷拉麵', '公館', '', '{}', '');")
    as_user(b, "select share_post('osm1', '築本屋', '公館', '', '{}', '');")
    with pytest.raises(RuntimeError, match="BAD_PHOTO_PATH"):
        as_user(a, f"select share_post('osm1', '築本屋', '公館', '', '{{}}', '', array['{b}/x.jpg']);")

    # 預設全校看得到；改成只給好友後：好友看得到、路人看不到
    assert as_user(a, "select me()->>'profile_visibility';") == "public"
    as_user(a, "select set_profile_visibility('friends');")
    out = as_user(b, f"select profile_of('{a}')::text;")
    assert '"ok" : true' in out and '"similarity" : 50' in out and "築本屋" in out
    assert "只有好友看得到" in as_user(c, f"select profile_of('{a}')->>'reason';")
    y, m = as_user(a, "select extract(year from now() at time zone 'Asia/Taipei')::int || ',' || "
                      "extract(month from now() at time zone 'Asia/Taipei')::int;").split(",")
    rows = as_user(b, f"select restaurant_name, cardinality(extra_photos), price, walk_minutes "
                      f"from profile_posts('{a}', {y}, {m}) order by id limit 1;")
    assert rows == "築本屋|2|160|6"
    assert as_user(c, f"select count(*) from profile_posts('{a}', {y}, {m});") == "0"
    as_user(a, "select set_profile_visibility('public');")
    assert as_user(c, f"select count(*) from profile_posts('{a}', {y}, {m});") == "2"
    assert as_user(a, "select me()->>'profile_visibility';") == "public"

    as_user(a, "select set_profile_visibility('private');")                  # 改成只有自己
    assert "不公開" in as_user(b, f"select profile_of('{a}')->>'reason';")


def test_notifications_and_edit_shared_post(db):
    """同感、加好友、飯局邀請、有人加入飯局都會通知對方；自己分享的食記可以修改。"""
    an, yu, mo = new_user("安安"), new_user("小魚"), new_user("阿莫")
    pid = as_user(an, "select share_post('osm1', '賢夫美食', '公館', '酥餅很香', '{一人食}', '', '{}', 60, 8);")
    assert as_user(an, "select unread_notifications();") == "0"

    # 同感 → 發文的人收到通知；取消同感 → 那則還沒讀的通知一起拿掉；自己按自己不通知
    as_user(yu, f"select toggle_cheer({pid});")
    assert as_user(an, "select unread_notifications();") == "1"
    assert as_user(an, "select kind, actor_name, restaurant_name, unread from my_notifications(10);") == "cheer|小魚|賢夫美食|t"
    as_user(yu, f"select toggle_cheer({pid});")
    assert as_user(an, "select unread_notifications();") == "0"
    as_user(yu, f"select toggle_cheer({pid});")
    as_user(yu, f"select toggle_cheer({pid});")
    as_user(yu, f"select toggle_cheer({pid});")                     # 反覆按也只留一則
    as_user(an, f"select toggle_cheer({pid});")
    assert as_user(an, "select count(*) from my_notifications(10);") == "1"

    # 好友連結：被加的人收到「加你為好友」
    code = as_user(an, "select my_friend_code();")
    as_user(mo, f"select add_friend_by_code('{code}');")
    assert as_user(an, "select actor_name from my_notifications(10) where kind = 'friend_added';") == "阿莫"

    # 點名邀請 → 被邀請的人收到；接受後主揪收到「加入了你的飯局」
    mid = as_user(an, "select create_meetup('osm1', '賢夫美食', '公館', now() + interval '1 day', 4, '', false, false, true);")
    as_user(an, f"select invite_friends({mid}, array['{mo}']::uuid[]);")
    assert as_user(mo, f"select kind, actor_name, restaurant_name from my_notifications(10) where meetup_id = {mid};") \
        == "meet_invite|安安|賢夫美食"
    as_user(mo, f"select respond_invite({mid}, true);")
    assert as_user(an, f"select actor_name from my_notifications(10) where kind = 'meet_join' and meetup_id = {mid};") == "阿莫"

    # 看過 → 標成已讀；別人看不到我的通知
    assert int(as_user(an, "select unread_notifications();")) >= 3
    as_user(an, "select mark_notifications_read();")
    assert as_user(an, "select unread_notifications();") == "0"
    assert as_user(yu, "select count(*) from my_notifications(10);") == "0"
    with pytest.raises(RuntimeError):
        as_user(an, "select * from notifications;")

    # 修改分享過的食記：只有本人能改，動態上看到的是新內容，同感留著
    assert as_user(yu, f"select update_post({pid}, 'osm1', '賢夫美食', '公館', '偷改', '{{}}');") == "f"
    assert as_user(an, f"select update_post({pid}, 'osm1', '賢夫美食', '公館', '蘿蔔絲餅更好吃', '{{一人食,期中救星}}', '', '{{}}', 70, 8);") == "t"
    out = as_user(yu, f"select restaurant_name, note, array_to_string(tags, ','), cheered from feed(50) where ref_id = {pid} and verb = 'post';")
    assert out == "賢夫美食|蘿蔔絲餅更好吃|一人食,期中救星|t"
    with pytest.raises(RuntimeError):                               # 不能偷放別人的照片路徑
        as_user(an, f"select update_post({pid}, 'osm1', '賢夫美食', '公館', 'x', '{{}}', '{yu}/a.jpg');")
