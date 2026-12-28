-- City of Glory: player-to-player trade. Apply to the game database only.
create table if not exists city_private.player_sales (
 id bigint generated always as identity primary key,
 buyer_id uuid not null references auth.users(id) on delete cascade,
 seller_id uuid not null references auth.users(id) on delete cascade,
 plot_id integer not null,
 product_id text not null references city_private.catalog(id),
 qty int not null check(qty between 1 and 50),
 unit_price numeric(12,2) not null check(unit_price>0 and unit_price<=999999.99),
 total numeric(18,2) not null check(total=unit_price*qty),
 request_id uuid not null,
 created_at timestamptz not null default now(),
 unique(buyer_id,request_id),check(buyer_id<>seller_id)
);
alter table city_private.player_sales enable row level security;
revoke all on city_private.player_sales from public,anon,authenticated;
create index if not exists player_sales_buyer_time_idx on city_private.player_sales(buyer_id,id desc);
create index if not exists player_sales_seller_time_idx on city_private.player_sales(seller_id,id desc);
create index if not exists player_sales_product_idx on city_private.player_sales(product_id);
CREATE OR REPLACE FUNCTION city_private.perform(p_action text, p_product text, p_qty integer, p_plot integer, p_user uuid, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 u uuid:=auth.uid(); w city_private.wallets%rowtype; loc public.game_players%rowtype; lot city_private.plots%rowtype;
 n int; units int; total int; amount numeric(18,2); capacity int; price numeric(12,2); sell_price numeric(12,2); chosen_price numeric(12,2); carton_size int; k text; item text; item_name text; product_name text;
 seller uuid; sw city_private.wallets%rowtype; req uuid; quoted numeric(12,2); existing city_private.player_sales%rowtype; purchase_payload jsonb;
 today date:=(now() at time zone 'Asia/Aden')::date; is_admin boolean; near_own boolean; result_text text:=''; dx int; dz int;
begin
 if u is null then raise exception 'سجّل الدخول أولاً'; end if;
 select * into loc from public.game_players where user_id=u;
 if not found then raise exception 'سجّل الدخول للمدينة أولاً'; end if;
 insert into city_private.wallets(user_id) values(u) on conflict do nothing;
 if p_action='player_buy' then
  select * into lot from city_private.plots where id=p_plot and usage in ('shop','branch') and owner_id is not null;
  if not found or lot.owner_id=u then raise exception 'اختر محل لاعب آخر';end if;
  seller:=lot.owner_id;
  -- Take both wallet locks in UUID order, including reciprocal purchases.
  perform v.user_id from city_private.wallets v where v.user_id in (u,seller) order by v.user_id for update;
 end if;
 select * into w from city_private.wallets where user_id=u for update;
 if not exists(select 1 from city_private.plots where owner_id=u and kind='starter') then
   select * into lot from city_private.plots where kind='starter' and owner_id is null order by id limit 1 for update skip locked;
   if not found then raise exception 'جميع المحلات محجوزة حالياً'; end if;
   update city_private.plots set owner_id=u,usage='shop' where id=lot.id;
 end if;
 is_admin:=exists(select 1 from city_private.admins where user_id=u);
 select exists(select 1 from city_private.plots where owner_id=u and usage in('shop','branch') and abs(loc.x-x)<=17 and abs(loc.z-z)<=17 and loc.walking) into near_own;
 n:=coalesce(p_qty,1);
 if n<1 or n>50 then raise exception 'الكمية من 1 إلى 50'; end if;
 k:=p_product;

 select c.wholesale,c.market,c.pack,c.name into price,sell_price,carton_size,product_name from city_private.catalog c where c.id=k;
 capacity:=100+50*w.shop+200*(select count(*)::int from city_private.plots where owner_id=u and usage='warehouse');
 if p_action='player_buy' then
  if price is null then raise exception 'اختر صنفاً صحيحاً';end if;
  if p_message is null or char_length(p_message)>160 then raise exception 'أعد اختيار الصنف';end if;
  begin
   purchase_payload:=p_message::jsonb;
   if coalesce(purchase_payload->>'price','') !~ '^[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'invalid price';end if;
   quoted:=(purchase_payload->>'price')::numeric;
   req:=(purchase_payload->>'request')::uuid;
   if req is null or quoted<0.01 then raise exception 'invalid request';end if;
  exception when others then raise exception 'أعد اختيار الصنف والسعر';end;
  select * into existing from city_private.player_sales where buyer_id=u and request_id=req;
  if found then
   if existing.seller_id<>seller or existing.plot_id<>p_plot or existing.product_id<>k or existing.qty<>n or existing.unit_price<>quoted then raise exception 'طلب شراء مكرر بمعطيات مختلفة';end if;
   result_text:='تم تسجيل الشراء سابقاً — '||existing.total||' ر.س';
  else
   if not coalesce(loc.walking and sqrt(power(loc.x-lot.x,2)+power(loc.z-lot.z,2))<=17,false) then raise exception 'ادخل محل اللاعب أولاً';end if;
   if not exists(select 1 from public.game_players g where g.user_id=seller and g.updated_at>now()-interval '15 seconds') then raise exception 'صاحب المحل غير متصل حالياً';end if;
   select * into sw from city_private.wallets where user_id=seller for update;
   if not found then raise exception 'المحل غير جاهز';end if;
   chosen_price:=coalesce((sw.prices->>k)::numeric,sell_price);
   if chosen_price<>quoted then raise exception 'تغيّر سعر الصنف، راجع السعر الجديد';end if;
   if coalesce((sw.shelves->>k)::int,0)<n then raise exception 'الكمية لم تعد متاحة على الرف';end if;
   select coalesce(sum(value::int),0) into total from jsonb_each_text(w.goods);
   if total+n>capacity then raise exception 'مستودعك ممتلئ';end if;
   amount:=chosen_price*n;
   if w.cash<amount then raise exception 'رصيدك غير كافٍ';end if;
   w.cash:=w.cash-amount;
   w.goods:=jsonb_set(w.goods,array[k],to_jsonb(coalesce((w.goods->>k)::int,0)+n));
   update city_private.wallets set shelves=jsonb_set(sw.shelves,array[k],to_jsonb((sw.shelves->>k)::int-n)),cash=sw.cash+amount,sales=sw.sales+amount,
    last_market_sale=jsonb_build_object('id',k,'name',product_name,'qty',n,'unit_price',chosen_price,'total',amount,'at',now(),'buyer',loc.name)
    where user_id=seller;
   insert into city_private.player_sales(buyer_id,seller_id,plot_id,product_id,qty,unit_price,total,request_id) values(u,seller,p_plot,k,n,chosen_price,amount,req);
   result_text:='تم شراء '||n||' × '||product_name||' من محل اللاعب بمبلغ '||amount||' ر.س';
  end if;
 elsif p_action in ('buy','buy_carton') then
  if price is null then raise exception 'اختر بضاعة صحيحة';end if;
  if not coalesce(loc.walking and abs(loc.x-45)<=17 and abs(loc.z-15)<=17,false) then raise exception 'ادخل متجر الجملة أولاً';end if;
  if p_action='buy_carton' then n:=n*carton_size;end if;
  select coalesce(sum(value::int),0) into total from jsonb_each_text(w.goods);
  if total+n>capacity then raise exception 'المستودع ممتلئ؛ طور المحل أو اشتر مستودعاً';end if;
  amount:=price*n;if w.cash<amount then raise exception 'رصيد غير كافٍ';end if;
  w.cash:=w.cash-amount;w.goods:=jsonb_set(w.goods,array[k],to_jsonb(coalesce((w.goods->>k)::int,0)+n));result_text:='تم شراء '||n||' وحدة من '||product_name||' بتكلفة '||amount||' ر.س افتراضي';
 elsif p_action='set_price' then
  if price is null then raise exception 'اختر صنفاً صحيحاً';end if;
  if p_message is null or p_message !~ '^[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'أدخل سعر بيع صحيحاً بمنزلتين عشريتين كحد أقصى';end if;
  chosen_price:=p_message::numeric;
  if chosen_price<0.01 or chosen_price>999999.99 then raise exception 'سعر البيع يجب أن يكون من 0.01 إلى 999999.99';end if;
  w.prices:=jsonb_set(w.prices,array[k],to_jsonb(chosen_price));result_text:='تم حفظ سعر بيع '||product_name||': '||chosen_price||' ر.س';
 elsif p_action='supply_all' then
  if not coalesce(near_own,false) then raise exception 'ادخل محلك لعرض جميع المشتريات';end if;
  total:=0;
  for item,units in select e.key,e.value::int from jsonb_each_text(w.goods) e join city_private.catalog c on c.id=e.key where e.value::int>0 loop
   w.shelves:=jsonb_set(w.shelves,array[item],to_jsonb(coalesce((w.shelves->>item)::int,0)+units));
   w.goods:=jsonb_set(w.goods,array[item],to_jsonb(0));
   total:=total+units;
  end loop;
  if total=0 then raise exception 'المستودع فارغ، اشتر بضاعة من الجملة أولاً';end if;
  result_text:='تم عرض جميع المشتريات: '||total||' وحدة، بأسعار البيع المحفوظة أو أسعار السوق';
 elsif p_action in('supply','sell') then
  if not coalesce(near_own,false) then raise exception 'ادخل محلك لعرض البضاعة';end if;
  if price is null or coalesce((w.goods->>k)::int,0)<n then raise exception 'البضاعة غير كافية';end if;
  if p_message is not null then
   if p_message !~ '^[0-9]{1,6}(\.[0-9]{1,2})?$' then raise exception 'أدخل سعر بيع صحيحاً';end if;
   chosen_price:=p_message::numeric;if chosen_price<0.01 or chosen_price>999999.99 then raise exception 'سعر البيع خارج النطاق';end if;
   w.prices:=jsonb_set(w.prices,array[k],to_jsonb(chosen_price));
  end if;
  w.goods:=jsonb_set(w.goods,array[k],to_jsonb((w.goods->>k)::int-n));w.shelves:=jsonb_set(w.shelves,array[k],to_jsonb(coalesce((w.shelves->>k)::int,0)+n));
  result_text:='تم عرض '||n||' وحدة من '||product_name||' بسعر '||coalesce((w.prices->>k)::numeric,sell_price)||' ر.س للواحدة';
 elsif p_action='unlist' then
  if not coalesce(near_own,false) then raise exception 'ادخل محلك أولاً';end if;
  if price is null or coalesce((w.shelves->>k)::int,0)<n then raise exception 'الكمية غير موجودة على الرف';end if;
  select coalesce(sum(value::int),0) into total from jsonb_each_text(w.goods);
  if total+n>capacity then raise exception 'المستودع ممتلئ';end if;
  w.shelves:=jsonb_set(w.shelves,array[k],to_jsonb((w.shelves->>k)::int-n));w.goods:=jsonb_set(w.goods,array[k],to_jsonb(coalesce((w.goods->>k)::int,0)+n));result_text:='أعدت البضاعة إلى المستودع';
 elsif p_action='shop_upgrade' then
  if not coalesce(near_own,false) then raise exception 'اذهب إلى محلك';end if;
  if w.shop>=25 then raise exception 'وصلت للحد الأعلى';end if;
  amount:=300*w.shop;if w.cash<amount then raise exception 'رصيد غير كافٍ';end if;
  w.cash:=w.cash-amount;w.shop:=w.shop+1;result_text:='تم تطوير المحل';
 elsif p_action='vehicle_upgrade' then
  if w.level>=25 then raise exception 'وصلت للحد الأعلى';end if;
  amount:=500*w.level;if w.cash<amount then raise exception 'رصيد غير كافٍ';end if;
  w.cash:=w.cash-amount;w.level:=w.level+1;result_text:='تمت ترقية السيارة';
 elsif p_action='hire' then
  if w.staff>=5 then raise exception 'لديك الحد الأعلى من الموظفين';end if;
  amount:=650;if w.cash<amount then raise exception 'تحتاج 650 لتوظيف عامل';end if;
  w.cash:=w.cash-amount;w.staff:=w.staff+1;result_text:='تم توظيف عامل، وستزيد مبيعاتك التلقائية';
 elsif p_action='buy_land' then
  select * into lot from city_private.plots where id=p_plot for update;
  if not found or lot.kind='starter' or lot.owner_id is not null then raise exception 'العقار غير متاح';end if;
  if w.cash<lot.price then raise exception 'رصيد غير كافٍ';end if;
  w.cash:=w.cash-lot.price;update city_private.plots set owner_id=u,usage='land' where id=p_plot;result_text:='أصبحت الأرض ملكك';
 elsif p_action in('house','branch','warehouse') then
  select * into lot from city_private.plots where id=p_plot and owner_id=u and usage='land' for update;
  if not found then raise exception 'اختر أرضاً تملكها';end if;
  if (p_action='house' and lot.kind<>'residential') or (p_action<>'house' and lot.kind<>'commercial') then raise exception 'نوع الأرض لا يسمح بهذا البناء';end if;
  amount:=case p_action when 'house' then 650 when 'branch' then 1100 else 700 end;
  if w.cash<amount then raise exception 'رصيد غير كافٍ';end if;
  w.cash:=w.cash-amount;update city_private.plots set usage=p_action where id=p_plot;result_text:='تم إنشاء العقار';
 elsif p_action='daily' then
  if w.last_daily=today then raise exception 'أخذت المكافأة اليوم بالفعل';end if;
  w.cash:=w.cash+150;w.last_daily:=today;result_text:='مكافأة يومية +150';
 elsif p_action='race_start' then
  if loc.walking then raise exception 'اركب السيارة أولاً';end if;
  if w.race_at is not null and now()-w.race_at<interval '5 minutes' then raise exception 'عندك تحدٍ قائم';end if;
  w.race_at:=now();w.race_x:=loc.x;w.race_z:=loc.z;w.race_distance:=0;result_text:='بدأ تحدي 300 متر';
 elsif p_action='race_cancel' then w.race_at:=null;result_text:='تم إلغاء التحدي';
 elsif p_action='race_finish' then
  if w.race_at is null or now()-w.race_at<interval '12 seconds' or now()-w.race_at>interval '10 minutes' or loc.walking or w.race_distance<290 or sqrt(power(loc.x-w.race_x,2)+power(loc.z-w.race_z,2))<35 then raise exception 'لم تتحقق شروط السباق بعد';end if;
  w.cash:=w.cash+150;w.races:=w.races+1;w.race_at:=null;result_text:='أنهيت السباق +150';
 elsif p_action='delivery_start' then
  if w.delivery_target is not null then raise exception 'عندك طلب توصيل قائم';end if;
  if not coalesce(loc.walking and abs(loc.x-45)<=17 and abs(loc.z-15)<=17,false) then raise exception 'استلم الطلب من متجر الجملة';end if;
  w.delivery_target:=1+floor(random()*3)::int;w.delivery_at:=now();result_text:='تم استلام طلب التوصيل';
 elsif p_action='delivery_finish' then
  if w.delivery_target is null then raise exception 'لا يوجد طلب توصيل';end if;
  dx:=case w.delivery_target when 1 then -60 when 2 then 60 else 0 end;
  dz:=case w.delivery_target when 1 then 60 when 2 then -60 else -90 end;
  if now()-w.delivery_at<interval '10 seconds' or sqrt(power(loc.x-dx,2)+power(loc.z-dz,2))>12 then raise exception 'اذهب إلى نقطة التسليم';end if;
  w.cash:=w.cash+200;w.deliveries:=w.deliveries+1;w.delivery_target:=null;w.delivery_at:=null;result_text:='تم التوصيل +200';
 elsif p_action='delivery_cancel' then w.delivery_target:=null;w.delivery_at:=null;result_text:='تم إلغاء الطلب';
 elsif p_action in('chat','announce') then
  if p_action='announce' and not is_admin then raise exception 'هذه صلاحية المدير فقط';end if;
  if w.muted then raise exception 'تم إيقاف المحادثة لحسابك';end if;
  if w.last_chat is not null and now()-w.last_chat<interval '2 seconds' then raise exception 'انتظر قليلاً قبل الإرسال';end if;
  if p_message is null or char_length(trim(p_message)) not between 1 and 200 then raise exception 'الرسالة من 1 إلى 200 حرف';end if;
  insert into city_private.messages(user_id,content,announcement) values(u,trim(p_message),p_action='announce');w.last_chat:=now();result_text:='تم الإرسال';
 elsif p_action='friend_request' then
  if p_user is null or p_user=u or not exists(select 1 from public.game_players where user_id=p_user) then raise exception 'اختر لاعباً آخر';end if;
  insert into city_private.friends(sender,receiver) values(u,p_user) on conflict do nothing;result_text:='تم إرسال طلب الصداقة أو أنه موجود';
 elsif p_action='friend_accept' then
  update city_private.friends set accepted=true where sender=p_user and receiver=u;
  if not found then raise exception 'لا يوجد طلب صداقة من هذا اللاعب';end if;result_text:='تم قبول الصداقة';
 elsif p_action='friend_remove' then
  delete from city_private.friends where (sender=u and receiver=p_user) or (sender=p_user and receiver=u);result_text:='تم إلغاء الصداقة أو الطلب';
 elsif p_action in('mute','unmute') then
  if not is_admin then raise exception 'هذه صلاحية المدير فقط';end if;
  if p_user=u then raise exception 'لا يمكن إيقاف حساب المدير';end if;
  update city_private.wallets set muted=(p_action='mute') where user_id=p_user;result_text:='تم تحديث صلاحية المحادثة';
 elsif p_action<>'sync' then raise exception 'عملية غير معروفة';
 end if;

 -- Actual NPC demand depends on the player's asking price relative to the market reference.
 if now()-w.last_sale>=interval '12 seconds' then
  w.last_sale:=now();
  select c.id,c.name,coalesce((w.prices->>c.id)::numeric,c.market)
   into item,item_name,chosen_price from city_private.catalog c
   where coalesce((w.shelves->>c.id)::int,0)>0
     and random()<city_private.demand(coalesce((w.prices->>c.id)::numeric,c.market),c.market)
   order by random() limit 1;
  if item is not null then
   units:=least((w.shelves->>item)::int,1+w.staff+(select count(*)::int from city_private.plots where owner_id=u and usage='branch'));
   amount:=chosen_price*units;w.shelves:=jsonb_set(w.shelves,array[item],to_jsonb((w.shelves->>item)::int-units));w.cash:=w.cash+amount;w.sales:=w.sales+amount;
   w.last_market_sale:=jsonb_build_object('id',item,'name',item_name,'qty',units,'unit_price',chosen_price,'total',amount,'at',now());
   if result_text='' then result_text:='زبائن اشتروا '||units||' من '||item_name||' بمبلغ '||amount||' ر.س';end if;
  elsif result_text='' and exists(select 1 from jsonb_each_text(w.shelves) t where t.value::int>0) and not exists(select 1 from city_private.catalog c where coalesce((w.shelves->>c.id)::int,0)>0 and city_private.demand(coalesce((w.prices->>c.id)::numeric,c.market),c.market)>0) then
   result_text:='لا يوجد طلب: أسعار جميع الأصناف المعروضة أعلى بكثير من السوق. خفّض السعر إذا أردت البيع.';
  end if;
 end if;
 update city_private.wallets set cash=w.cash,goods=w.goods,shelves=w.shelves,sales=w.sales,prices=w.prices,last_market_sale=w.last_market_sale,level=w.level,shop=w.shop,staff=w.staff,races=w.races,deliveries=w.deliveries,last_sale=w.last_sale,last_daily=w.last_daily,race_at=w.race_at,race_x=w.race_x,race_z=w.race_z,race_distance=w.race_distance,delivery_target=w.delivery_target,delivery_at=w.delivery_at,last_chat=w.last_chat where user_id=u;
 return jsonb_build_object(
 'message',result_text,'admin',is_admin,'catalog_version','2026-12-27-v1','state',jsonb_build_object('cash',w.cash,'goods',w.goods,'shelves',w.shelves,'sales',w.sales,'prices',w.prices,'last_market_sale',w.last_market_sale,'level',w.level,'shop',w.shop,'staff',w.staff,'races',w.races,'deliveries',w.deliveries,'daily',w.last_daily=today,'delivery_target',w.delivery_target,'race_distance',w.race_distance,'race_active',w.race_at is not null and now()-w.race_at<interval '10 minutes','capacity',capacity,'muted',w.muted),
 'plots',(select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'x',p.x,'z',p.z,'kind',p.kind,'price',p.price,'owner_id',p.owner_id,'owner_name',g.name,'usage',p.usage) order by p.id),'[]'::jsonb) from city_private.plots p left join public.game_players g on g.user_id=p.owner_id),
 'leaderboard',(select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from (select g.user_id,g.name,v.cash,v.sales,v.races,v.deliveries,(select count(*) from city_private.plots p where p.owner_id=g.user_id) as properties from city_private.wallets v join public.game_players g using(user_id) order by v.cash desc,v.user_id limit 20) t),
 'messages',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]'::jsonb) from (select m.id,g.name,m.content,m.announcement,m.created_at from city_private.messages m join public.game_players g using(user_id) order by m.id desc limit 35) t),
 'friends',(select coalesce(jsonb_agg(jsonb_build_object('user_id',g.user_id,'name',g.name,'accepted',f.accepted,'incoming',f.receiver=u)),'[]'::jsonb) from city_private.friends f join public.game_players g on g.user_id=case when f.sender=u then f.receiver else f.sender end where f.sender=u or f.receiver=u),
 'players',(select coalesce(jsonb_agg(jsonb_build_object('user_id',g.user_id,'name',g.name,'online',g.updated_at>now()-interval '15 seconds','muted',case when is_admin then v.muted else null end) order by g.name),'[]'::jsonb) from public.game_players g left join city_private.wallets v using(user_id)),
 'shop_offers',(select coalesce(jsonb_object_agg(t.user_id,t.offers),'{}'::jsonb) from (select v.user_id,
     (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'qty',e.value::int,'price',coalesce((v.prices->>c.id)::numeric,c.market)) order by c.id),'[]'::jsonb)
      from jsonb_each_text(v.shelves) e join city_private.catalog c on c.id=e.key where e.value::int>0) as offers
     from city_private.wallets v join public.game_players g using(user_id)
     where v.user_id<>u and g.updated_at>now()-interval '15 seconds') t),
 'player_sales',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id desc),'[]'::jsonb) from
    (select a.id,a.created_at,a.product_id,a.qty,a.unit_price,a.total,(a.buyer_id=u) as purchase,case when a.buyer_id=u then gs.name else gb.name end as other_name
     from city_private.player_sales a join public.game_players gs on gs.user_id=a.seller_id join public.game_players gb on gb.user_id=a.buyer_id
     where a.buyer_id=u or a.seller_id=u order by a.id desc limit 12) t),
 'admin_stats',case when is_admin then jsonb_build_object('players',(select count(*) from public.game_players),'online',(select count(*) from public.game_players where updated_at>now()-interval '15 seconds'),'properties',(select count(*) from city_private.plots where owner_id is not null),'cash',(select sum(cash) from city_private.wallets)) else null end);
end $function$
;
revoke all on function city_private.perform(text,text,integer,integer,uuid,text) from public,anon;
grant execute on function city_private.perform(text,text,integer,integer,uuid,text) to authenticated;