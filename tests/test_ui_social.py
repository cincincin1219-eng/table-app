"""介面情境測試：用假的 Flet 和假的雲端，模擬兩位台大學生從登入到一起吃飯。"""
import asyncio
import inspect
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "fakeflet"))
sys.path.insert(0, str(HERE.parent / "src"))

import flet as ft  # noqa: E402  （假的）

if not hasattr(ft, "UPDATES"):                      # 環境裡如果裝了真的 Flet 就略過
    import pytest
    pytest.skip("需要測試用的假 Flet", allow_module_level=True)

import main as app  # noqa: E402
from core.cloud_fake import FakeCloud  # noqa: E402


def walk(c, out, seen):
    if id(c) in seen:
        return
    seen.add(id(c))
    if isinstance(c, ft.Control):
        out.append(c)
        for v in list(c.__dict__.values()):
            if isinstance(v, ft.Control):
                walk(v, out, seen)
            elif isinstance(v, (list, tuple)):
                for x in v:
                    if isinstance(x, ft.Control):
                        walk(x, out, seen)
                    elif isinstance(x, (list, tuple)):
                        for y in x:
                            if isinstance(y, ft.Control):
                                walk(y, out, seen)


def controls(page):
    out, seen = [], set()
    walk(page.controls[0], out, seen)
    for d in page.dialogs:
        walk(d, out, seen)
    return out


def texts(c):
    out = []
    walk(c, out, set())
    return [text_of(x) for x in out if type(x).__name__ == "Text"]


def text_of(t):
    v = t.__dict__.get("value")
    return v if v is not None else (t.args[0] if t.args else "")


async def call(handler, event=None):
    r = handler(event)
    if inspect.isawaitable(r):
        await r


async def click(page, label, nth=0):
    hits = [c for c in controls(page) if callable(getattr(c, "on_click", None)) and label in texts(c)]
    hits += [c for c in page.dialogs[-1:] for c in controls(page) if type(c).__name__ == "TextButton"
             and getattr(c, "content", None) == label]
    assert hits, f"找不到按鈕「{label}」；畫面上的字：{all_text(page)[:60]}"
    hits.sort(key=lambda c: len(texts(c)))                # 最貼近那幾個字的按鈕，而不是整張卡片
    await call(hits[nth].on_click)


def all_text(page):
    return [text_of(c) for c in controls(page) if type(c).__name__ == "Text"]


class Ev:
    def __init__(self, control):
        self.control = control


async def type_into(page, hint, value):
    field = next(c for c in controls(page) if type(c).__name__ == "TextField" and getattr(c, "hint_text", "") == hint)
    field.value = value
    await call(field.on_change, Ev(field))


def toasts(page):
    return [d.args[0].args[0] for d in page.dialogs if type(d).__name__ == "SnackBar"]


async def join(page, name, dept):
    await click(page, "我的")
    await click(page, "取個暱稱加入")
    await type_into(page, "暱稱（20 字內）", name)
    await type_into(page, "系所，例如：資工系（可略過）", dept)
    await click(page, "加入")


async def open_app(cloud, session="", route=""):
    """模擬一支手機打開 App：每支手機有自己的儲存空間（裡面記著自己的帳號）。"""
    ft._PREFS.clear()
    if session:
        ft._PREFS["table.session"] = session
    page = ft.Page()
    page.route = route
    await app.main(page, cloud=cloud)
    return page


def test_two_students_meet_up():
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        assert "看看台大今天吃什麼" in all_text(page)           # 還沒加入：邀請卡＋範例

        # 安安的手機：取暱稱加入、助力、開飯局、分享一餐
        await join(page, "安安", "資工系")
        assert "安安" in all_text(page) and any("歡迎加入" in t for t in toasts(page))
        an_session = cloud.dump_session()
        await click(page, "探索")
        await click(page, "公館捷運站")            # 店變多了，從公館出發大狗麵線才排得進前 20 家
        await click(page, "大狗麵線")
        await click(page, "助力")
        assert any("助力 +1" in t for t in toasts(page))
        await click(page, "揪人一起吃")
        await click(page, "我同意飯局公約")
        await click(page, "開團")
        assert any("飯局開好了" in t for t in toasts(page))
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "記錄這一餐").on_click)
        await type_into(page, "店名，例如：巷尾麵舖", "大狗麵線")
        await type_into(page, "一兩句就好：今天的主角是什麼？", "麵線很滑，下雨天剛好")
        await click(page, "記下這一餐")
        assert any("分享到校園動態" in t for t in toasts(page))
        assert "麵線很滑，下雨天剛好" in all_text(page)

        # 小魚的手機：加入、看動態、同感、加入飯局（第一次要同意公約）、翻字卡、做測驗
        page = await open_app(cloud)
        await join(page, "小魚", "資工系")
        await click(page, "動態")
        text = all_text(page)
        assert "本週助力排行" in text and any("大狗麵線" == t for t in text) and "麵線很滑，下雨天剛好" in text
        # 版面：上面是助力排行、飯局，下面才是食記
        assert text.index("本週助力排行") < text.index("正在揪的飯局") < text.index("最新食記") < text.index("麵線很滑，下雨天剛好")
        await click(page, "同感")
        await click(page, "飯局")
        assert any("1 位同系" in t for t in all_text(page))
        await click(page, "加入")
        await click(page, "我同意")
        assert any("加入了" in t for t in toasts(page))
        await click(page, "查看")
        assert "破冰字卡，大家輪流抽" in " ".join(all_text(page))
        first = [t for t in all_text(page) if t.startswith("CARD")][0]
        await click(page, "下一張")
        assert [t for t in all_text(page) if t.startswith("CARD")][0] != first
        await click(page, "退出飯局")
        await click(page, "我的")
        await click(page, "吃貨派別測驗")
        for _ in range(8):
            option = [c for c in controls(page) if callable(getattr(c, "on_click", None))
                      and type(c).__name__ == "Container" and getattr(c, "border", None) is not None
                      and len(texts(c)) == 2][0]
            await call(option.on_click)
        assert "YOUR TABLE TYPE · 你的吃貨派別".upper() in all_text(page)
        await click(page, "設為我的稱號")
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "關閉").on_click)
        await click(page, "改暱稱")
        await type_into(page, "暱稱（20 字內）", "小魚兒")
        await click(page, "儲存")
        assert "小魚兒" in all_text(page)

        # 安安再打開 App：自動還是安安，看到稱號動態，排行榜有大狗麵線
        page = await open_app(cloud, an_session)
        assert "看看台大今天吃什麼" not in all_text(page)
        assert "1 人這週測了吃貨派別" in all_text(page) and any(t.startswith("好友 小魚兒 是「") or t.startswith("最多：") for t in all_text(page))
        await click(page, "探索")
        assert "1 人助力" in " ".join(all_text(page))

    asyncio.run(scenario())


def test_without_cloud_config_app_still_works():
    async def scenario():
        ft._PREFS.clear()
        page = ft.Page()
        from core.cloud import Cloud
        await app.main(page, cloud=Cloud("", ""))              # 等於 config.py 空白（不管這台電腦有沒有填金鑰）
        assert "我的餐桌" in all_text(page)
        await click(page, "飯局")
        assert "社群功能還沒開通" in all_text(page)
        await click(page, "探索")
        assert "社群功能還沒開通" in all_text(page)

    asyncio.run(scenario())


def test_navigation_uses_shop_name_except_chains():
    """導航用「店名＋地區」讓 Google 地圖找到正確位置；連鎖店才用座標，避免帶去別家分店。"""
    import main
    from core.data import load_restaurants
    rs = {r.name: r for r in load_restaurants()}
    url = main.walk_url(rs["築本屋"])
    assert "travelmode=walking" in url and "%E7%AF%89%E6%9C%AC%E5%B1%8B" in url    # 築本屋
    import dataclasses
    chain = dataclasses.replace(rs["築本屋"], name="麥當勞")     # 圖鑑沒有連鎖店，自己做一家測
    assert main.place_query(chain).replace(".", "").replace(",", "").isdigit()


def test_friend_link_and_friends_only_meetup():
    """訪談：有人覺得跟陌生人吃飯不自在 → 好友連結＋只給好友看的飯局。"""
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        await join(page, "安安", "資工系")
        await click(page, "好友")
        code = await cloud.my_friend_code()
        link = next(t for t in all_text(page) if "/#/friend/" in t)
        assert link.endswith(code)
        assert any(type(c).__name__ == "Image" for c in controls(page))          # QR code
        an_session = cloud.dump_session()

        # 小魚打開好友連結：先取暱稱，加入後自動成為好友
        page = await open_app(cloud, route=f"/friend/{code}")
        assert any("先取個暱稱加入" in t for t in toasts(page))
        await type_into(page, "暱稱（20 字內）", "小魚")
        await click(page, "加入")
        assert any("你和 安安 成為好友了" in t for t in toasts(page))
        yu_session = cloud.dump_session()

        # 安安開「只給好友」的飯局
        page = await open_app(cloud, an_session)
        await click(page, "飯局")
        await click(page, "開一個飯局")
        await type_into(page, "店名，從清單裡選一家", "築本屋")
        await click(page, "只給好友")
        await click(page, "我同意飯局公約")
        await click(page, "開團")
        assert any("只有好友看得到" in t for t in toasts(page))

        # 不是好友的 Leo 看不到
        page = await open_app(cloud)
        await join(page, "Leo", "經濟系")
        await click(page, "飯局")
        assert "築本屋" not in all_text(page)

        # 小魚看得到、有「好友限定」
        page = await open_app(cloud, yu_session)
        await click(page, "飯局")
        assert "築本屋" in all_text(page) and any("好友限定" in t for t in all_text(page))
        await click(page, "我的")
        await click(page, "好友")
        assert "安安" in all_text(page)

    asyncio.run(scenario())


def test_private_meetup_invite_schedule_and_link():
    """私人飯局：點名邀請 → 對方在「我的行程」接受；飯局連結讓不是好友的人也能加入。"""
    cloud = FakeCloud()

    async def scenario():
        # 小魚先取暱稱，把好友連結給安安
        page = await open_app(cloud)
        await join(page, "小魚", "資工系")
        yu_code = await cloud.my_friend_code()
        yu_session = cloud.dump_session()

        page = await open_app(cloud, route=f"/friend/{yu_code}")
        await type_into(page, "暱稱（20 字內）", "安安")
        await click(page, "加入")
        an_session = cloud.dump_session()

        # 安安開私人飯局，點名邀請小魚
        await click(page, "飯局")
        await click(page, "開一個飯局")
        await type_into(page, "店名，從清單裡選一家", "築本屋")
        await click(page, "私人")
        assert any("點名邀請" in t for t in all_text(page))
        await click(page, "小魚")
        await click(page, "我同意飯局公約")
        await click(page, "開團")
        assert any("已邀請 1 位好友" in t for t in toasts(page))
        assert any(t.startswith("我的行程") for t in all_text(page))
        assert "築本屋" in all_text(page) and any("你是主揪" in t for t in all_text(page))
        mid = next(iter(cloud.meetups))
        code = await cloud.meetup_invite_code(mid)

        # 小魚：我的行程有邀請卡 → 接受
        page = await open_app(cloud, yu_session)
        await click(page, "飯局")
        assert any("1 個邀請" in t for t in all_text(page))
        await click(page, "我的行程（1 個邀請）")
        assert any("安安 邀請你" in t for t in all_text(page))
        await click(page, "看邀請")
        await click(page, "接受邀請")
        await click(page, "我同意")                    # 第一次參加飯局要先同意公約
        assert any("接受了" in t for t in toasts(page))

        # 不是好友的 Leo 用飯局連結加入
        page = await open_app(cloud, route=f"/meet/{code}")
        await type_into(page, "暱稱（20 字內）", "Leo")
        await click(page, "加入")
        await click(page, "我同意")
        assert any("加入了 築本屋 的飯局" in t for t in toasts(page))

        # 安安的行程：3 人、有「加入行事曆」
        page = await open_app(cloud, an_session)
        await click(page, "飯局")
        await click(page, "我的行程")
        assert any("3/4 人" in t for t in all_text(page))
        assert "加入行事曆" in all_text(page)

    asyncio.run(scenario())


def jpeg_bytes(color):
    import io
    from PIL import Image
    buf = io.BytesIO()
    Image.new("RGB", (64, 64), color).save(buf, "JPEG")
    return buf.getvalue()


def test_profile_page_photos_custom_tags_and_invite():
    """個人頁：多張照片＋自訂標籤的食記會出現在個人頁；好友看得到口味相似度，可以直接約吃飯。"""
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        await join(page, "阿明", "電機系")
        ming_id = cloud.user_id
        code = await cloud.my_friend_code()
        # 記一餐：兩張照片、自訂標籤、分享
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "記錄這一餐").on_click)
        await type_into(page, "店名，例如：巷尾麵舖", "築本屋")
        ft.NEXT_PICK.append(jpeg_bytes("red"))
        await click(page, "加照片（最多 5 張，可略過）")
        ft.NEXT_PICK.append(jpeg_bytes("blue"))
        await click(page, "1/5")
        assert "2/5" in all_text(page)
        await type_into(page, "自訂標籤，例如：期中救星", "期中救星")
        await click(page, "加入", nth=0)
        assert "#期中救星" in all_text(page)
        await click(page, "記下這一餐")
        post = next(iter(cloud.posts.values()))
        assert post["tags"] == ["期中救星"] and len(post["extra"]) == 1 and post["photo"]

        # 小魚加阿明好友，也去過築本屋 → 個人頁看得到、相似度 100%
        page = await open_app(cloud, route=f"/friend/{code}")
        await type_into(page, "暱稱（20 字內）", "小魚")
        await click(page, "加入")
        await cloud.share_post("osm0", "築本屋", "公館", "", [], "")
        cloud.posts[max(cloud.posts)]["rid"] = post["rid"]
        await open_main_user(page, ming_id)
        text = all_text(page)
        assert "阿明" in text and "100%" in text and "你們的口味相似度" in text
        assert any("1" == t for t in text)                         # 這個月 1 餐
        await click(page, "約 阿明 吃飯")
        assert any("點名邀請（已選 1 位）" in t for t in all_text(page))

    async def open_main_user(page, uid):
        # 從好友名單點進去
        await click(page, "我的")
        await click(page, "好友")
        await click(page, "阿明")

    asyncio.run(scenario())


def test_feed_summarizes_quiz_and_boosts():
    """使用者變多時，測驗結果和助力不會一人一列洗版：收成派別統計＋本週助力排行，點名字能進個人頁。"""
    cloud = FakeCloud()
    names = ["大明", "haha", "小明", "笑笑羊", "阿草"]

    async def scenario():
        for i, name in enumerate(names):
            page = await open_app(cloud)
            await join(page, name, "")
            await cloud.set_title("芋頭派守護神" if i < 3 else "公館宵夜巡守隊", "taro" if i < 3 else "nightowl")
            await cloud.boost("osmA", "Gia越式河粉", "校內")
            if i % 2 == 0:
                await cloud.boost("osmB", "墨洋拉麵", "公館")
            if i == 0:
                for k in range(3):
                    await cloud.boost(f"osmX{k}", f"小店{k}", "公館")
        page = await open_app(cloud)
        await join(page, "新同學", "")
        await click(page, "動態")
        await asyncio.sleep(0)
        state_text = all_text(page)
        joined = " ".join(state_text)
        assert "5 人這週測了吃貨派別" in joined and "最多：芋頭派守護神 3 人" in joined
        assert "本週助力排行" in joined and "Gia越式河粉" in joined and "墨洋拉麵" in joined
        assert "測出" not in joined and "幫「" not in joined         # 不再一人一列
        assert "小店0" not in joined and "看全部 5 家 ›" in joined    # 只顯示前 3 名
        await click(page, "看全部 5 家 ›")
        assert "小店0" in " ".join(all_text(page))
        await click(page, "看每個人的結果 ›")
        joined = " ".join(all_text(page))
        assert "「公館宵夜巡守隊」" in joined
        await click(page, "笑笑羊")                                  # 點名字 → 個人頁
        assert "笑笑羊" in " ".join(all_text(page))
        return page

    page = asyncio.run(scenario())
    assert page is not None


def test_dump_shares_the_image_itself():
    """分享到 IG／Threads 是把圖片本身丟進手機分享選單，不是只分享連結；瀏覽器不支援時改成存檔。"""
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        await click(page, "我的")
        await click(page, "每月 Dump")
        ft.SHARED.clear(); ft.SAVED.clear()
        await click(page, "分享圖片到 IG／Threads")
        files, kw = ft.SHARED[-1]
        assert files[0].mime_type == "image/png" and files[0].data[:8] == b"\x89PNG\r\n\x1a\n"
        assert not ft.SAVED
        ft.SHARE_STATUS[0] = "unavailable"                     # 電腦版瀏覽器不支援分享檔案 → 存檔
        try:
            await click(page, "分享圖片到 IG／Threads")
            assert ft.SAVED and ft.SAVED[-1]["src_bytes"][:4] == b"\x89PNG"
        finally:
            ft.SHARE_STATUS[0] = "success"

    asyncio.run(scenario())


def test_edit_own_entry():
    """自己的食記可以再編輯：改店名、短評、標籤、照片，不會變成兩篇。"""
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "記錄這一餐").on_click)
        await type_into(page, "店名，例如：巷尾麵舖", "賢夫美食")
        ft.NEXT_PICK.append(jpeg_bytes("red"))
        await click(page, "加照片（最多 5 張，可略過）")
        ft.NEXT_PICK.append(jpeg_bytes("blue"))
        await click(page, "1/5")
        await type_into(page, "一兩句就好：今天的主角是什麼？", "酥餅很香")
        await click(page, "記下這一餐")
        await click(page, "酥餅很香")                                    # 打開這篇食記
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "更多").on_click)
        await click(page, "編輯")
        text = all_text(page)
        assert "編輯食記" in text and "2/5" in text                       # 原本的內容和兩張照片都帶進來
        await type_into(page, "一兩句就好：今天的主角是什麼？", "酥餅很香，蘿蔔絲餅更好吃")
        await click(page, "#一人食")
        await click(page, "儲存修改")
        text = all_text(page)
        assert any("已更新這篇食記" in t for t in toasts(page))
        assert "酥餅很香，蘿蔔絲餅更好吃" in text and "編輯食記" not in text   # 回到更新後的食記
        from core import journal
        import main as m
        entries = journal.loads(ft._PREFS[m.KEY_ENTRIES])                 # 還是只有一篇，內容是新的
        assert len(entries) == 1 and entries[0].note == "酥餅很香，蘿蔔絲餅更好吃"
        assert entries[0].tags == ["一人食"] and entries[0].has_photo and entries[0].extra_photos == 1

    asyncio.run(scenario())


def test_notifications_and_edit_syncs_shared_post():
    """有人按同感 → 發文的人打開 App 看到鈴鐺紅點與通知；編輯分享過的食記，動態上的那篇一起更新。"""
    cloud = FakeCloud()

    async def scenario():
        page = await open_app(cloud)
        await join(page, "安安", "")
        an_session = cloud.dump_session()
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "記錄這一餐").on_click)
        await type_into(page, "店名，例如：巷尾麵舖", "賢夫美食")
        await type_into(page, "一兩句就好：今天的主角是什麼？", "酥餅很香")
        await click(page, "記下這一餐")
        pid = next(iter(cloud.posts))
        an_phone = dict(ft._PREFS)                           # 安安手機裡的資料

        page2 = await open_app(cloud)                       # 小魚按同感
        await join(page2, "小魚", "")
        await click(page2, "動態")
        await click(page2, "同感")
        assert (pid, cloud.user_id) in cloud.cheers

        ft._PREFS.clear()                                     # 安安再打開 App：鈴鐺有 1
        ft._PREFS.update(an_phone)
        cloud.load_session(an_session)
        page = ft.Page()
        await app.main(page, cloud=cloud)
        await click(page, "動態")
        bell = next(c for c in controls(page) if getattr(c, "tooltip", "") == "通知")
        assert "1" in texts(bell)
        await call(bell.on_click)
        assert "小魚 對你在「賢夫美食」的食記有同感" in all_text(page)
        assert await cloud.unread_notifications() == 0       # 看過就算已讀
        await click(page, "小魚 對你在「賢夫美食」的食記有同感")   # 點通知 → 打開那篇食記
        assert "酥餅很香" in all_text(page)

        # 編輯：動態上的那篇一起改，同感留著
        await call(next(c for c in controls(page) if getattr(c, "tooltip", "") == "更多").on_click)
        await click(page, "編輯")
        assert any("校園動態上的那篇也會一起更新" in t for t in all_text(page))
        await type_into(page, "一兩句就好：今天的主角是什麼？", "酥餅很香，蘿蔔絲餅更好吃")
        await click(page, "儲存修改")
        assert any("校園動態上的那篇也改好了" in t for t in toasts(page))
        assert cloud.posts[pid]["note"] == "酥餅很香，蘿蔔絲餅更好吃" and len(cloud.posts) == 1
        assert any(p == pid for p, _ in cloud.cheers)

    asyncio.run(scenario())
