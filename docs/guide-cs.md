# QUANT 1.24.0

QUANT je sada 103 nástrojů pro Windows x64. Spusť **QUANT.exe** vedle složky **tools**.

## Stažení

Z [veřejného vydání](https://github.com/noqter/QUANT/releases/latest) si stáhni **QUANT-Setup.exe** nebo offline instalátor **QUANT-Setup.msi**. [Zdrojový kód](https://github.com/noqter/QUANT) je dostupný pod [licencí MIT](../LICENSE). Archiv zdrojů neobsahuje binární nástroje. Sestavení popisuje oddíl [Vývoj](#vývoj).

## První spuštění

Průvodce má čtyři stránky. Použij kolečko, šipky, tečky nebo tlačítka. Esc ho přeskočí. Nová instalace ho nabídne při prvním spuštění, na stávajícím PC ho otevřeš v **Nastavení → Obecné → Spustit průvodce**. Jazyk přepneš kliknutím na **Čeština / English** dole v boční nabídce nebo ve stejné záložce. Najdeš tam spouštění po přihlášení do Windows a přepínač pro uvítací okno. Po startu Windows se otevře okno s pozdravem, zavřeš ho křížkem (QUANT běží dál u hodin) nebo tlačítkem Pokračovat.

Výchozí nastavení zapíná klipování na pozadí. V **Nástroje → Klipování** ho můžeš zastavit, v **Nastavení → Obecné** můžeš vypnout klipy po spuštění.

## Přenos na jiné PC

Pro Windows 10 a 11 x64 rozbal celý ZIP, pak spusť **QUANT.exe**. Knihovny DLL a složka **tools** patří k programu. Nastavení si každý uživatel ukládá do vlastního profilu Windows. Verze N může potřebovat [Media Feature Pack](https://support.microsoft.com/en-us/windows/experience/platform-variants/media-feature-pack-for-windows-n). Podpora snímání, zvukových funkcí a ovládání monitoru závisí na ovladačích a dostupných zařízeních.

## Limiter

V nabídce **Další → Pomůcky → Limiter** klikni na název cíle. Vyhledej aplikaci nebo číslo PID. Záložka **Aplikace** sloučí procesy stejného názvu a nastaví jim společný limit. Záložka **Procesy** vybere jediný běžící proces. Volba **Celý počítač** omezí všechny aplikace dohromady. V jednu chvíli je aktivní jeden limit.

Pokud nevíš, který proces stahuje, klikni na **Kdo stahuje?** a potvrď oprávnění správce. Windows poskytne počty přijatých bajtů přes ETW. Po několika sekundách uvidíš nejaktivnější procesy nahoře. Přehled zachycuje i streamy a další síťový provoz, nerozlišuje jednotlivé soubory ani karty prohlížeče. Nezapisuje obsah přenosů ani trasovací soubor. Při výběru řádku nebo odchodu z přehledu měření skončí. Během aktivního omezení je přehled jen pro čtení.

Klikni na požadovaný řádek, nastav rychlost a potvrď **Zapnout limit**. Pro konkrétní PID se ověřuje i čas spuštění. Jakmile proces skončí, limit se vypne. Po novém spuštění programu vyber nový PID. Pokud chceš zahrnout i nové procesy stejného názvu, použij místo PID celou aplikaci.

Nastav předvolbu nebo klikni na číslo a zadej vlastní hodnotu. Přepínač **Mb/s** (megabity) a **MB/s** (megabajty) převádí hodnotu beze změny rychlosti. Například 40 Mb/s odpovídá 5 MB/s. Rozsah je 0,1 až 10 000 Mb/s.

Tlačítko **Zapnout limit** připraví [WinDivert 2.2.2](https://github.com/basil00/WinDivert/releases/tag/v2.2.2) z oficiálního archivu, ověří SHA-256 a požádá o souhlas správce pro samostatný proces. Windows může ovladač zablokovat. Případná omezení zabezpečení ponech zapnutá. Ovladač se nepoužívá, dokud limit poprvé nezapneš.

Graf hned po otevření ukazuje příchozí provoz celého počítače podle síťových adaptérů Windows, včetně místní sítě. Měření nevyžaduje správce. Po zapnutí limitu začne nový graf pouze pro vybraný cíl a počítá přijatá data včetně síťových hlaviček. Historie pokrývá posledních 30 sekund. Najetím na křivku zjistíš hodnotu v daném okamžiku. Oranžová čárkovaná čára ukazuje nastavený limit, když se vejde do měřítka grafu. Rychlost můžeš změnit i během přenosu. Pro změnu aplikace nejdřív vypni limit. Minimalizace do oznamovací oblasti nechá omezení zapnuté, úplné ukončení QUANT ho vypne. Další spuštění si pamatuje volby, limit se automaticky nezapíná.

Omezení se týká příchozích dat TCP a UDP včetně přenosů v místní síti. Vynechává komunikaci uvnitř počítače a neomezuje odesílání. Při výběru aplikace se pravidelně obnovují její místní porty. Nová krátká spojení mohou proběhnout před obnovením seznamu a porty sdílené s jinými procesy se při cíleném omezení přeskočí. Může se zvýšit odezva, zejména při nízkém limitu pro celý počítač. Účelem je omezit dlouhodobou rychlost, krátké špičky jsou možné.

## Fit, Reframe a Voice Split

- **Fit** převede video do MP4 se zvoleným limitem 1 až 4096 MB (1 MB = 1 000 000 bajtů). Podle délky spočítá prostor pro obraz a zvuk, použije dva průchody a ověří velikost souboru. Pokud se nevejde, zkus větší limit nebo kratší video.
- **Reframe** uloží svislé MP4 1080 × 1920. Při sledování pohybu posouvá výřez do stran podle změn v obraze. Pokud je důležitý střed, například zaměřovač ve hře, zvol pevný střed.
- **Voice Split** uloží do Audio samostatné stopy FLAC. Při prvním použití stáhne přibližně 49 MB modelů [Spleeter](https://github.com/deezer/spleeter) ve formátu [ONNX](https://github.com/k2-fsa/sherpa-onnx/releases/tag/source-separation-models), ověří SHA-256 a uloží je do %APPDATA%\QUANT\Models. Zpracování běží na CPU, zvuk se neodesílá. Dvě stopy oddělí hlas a pozadí. Tři stopy dále rozdělí pozadí na harmonické a perkusivní složky, takže například bicí mohou skončit mezi ruchy. U dlouhých nahrávek nech volné místo na dočasný nekomprimovaný zvuk.

## Duplicate a Restore

**Duplicate** projde složku včetně podsložek. Přesné kopie porovnává podle velikosti a SHA-256. Volba I podobné navíc porovná zmenšené fotky a tři snímky z každého videa podobné délky. Zvuk u podobných videí neporovnává. Výsledky otevři v Průzkumníku a zkontroluj. Soubory se nemažou. Prázdné soubory, odkazy a offline soubory se vynechávají.

**Restore** umí otevřít koš nebo připravit hloubkové hledání v [Microsoft Windows File Recovery](https://support.microsoft.com/en-us/windows/experience/backup-recovery/windows-file-recovery). Přestaň zapisovat na zdroj, ideálně ho připoj k jinému PC s již instalovaným nástrojem. Připoj jiný cílový disk, vyber typ souborů a potvrď hledání v okně Microsoftu. Pokud přímé spuštění selže, zkopíruj příkaz do Terminálu správce. Výsledky hledej ve složce Recovery na cílové jednotce. Přepsaná nebo již vyčištěná data nelze obnovit.

## Stahování v kategorii Online

Vyber jednu z osmi služeb a potom formát **MP4** pro video nebo **MP3** pro zvuk. U Streamable vlož odkaz na klip, u Dailymotion odkaz na video nebo zkrácený odkaz dai.ly. U X (Twitteru) použij odkaz na veřejný příspěvek s videem na x.com nebo twitter.com. Pokud obsahuje více videí, stáhne se první. Kvalita a dostupnost závisí na zdroji.

V kategorii Online vyber Instagram a vlož veřejný odkaz na Reel nebo videopříspěvek. MP4 uloží video, MP3 jen zvuk ve zvoleném datovém toku. U příspěvku s více videi se uloží první video.

Když přenos selže, QUANT může zkusit jiný formát a ověřit dostupnost streamů. Před uložením zkontroluje, jestli soubor obsahuje požadovanou obrazovou nebo zvukovou stopu. Soukromá videa a obsah vyžadující přihlášení nemusí být dostupné.

U TikTok → MP4 vyber **Bez vodoznaku**, pokud chceš vynechat verze označené zdrojem jako opatřené vodoznakem. Pokud zbyde jen označená verze, můžeš zvolit **Nejlepší dostupné**. Logo vložené přímo do obrazu zůstane. Stahuj jen obsah, který smíš uložit. Soukromá videa a odkazy vyžadující přihlášení nemusí fungovat.

Island, Portal, Deck, Pulse a Pocket jsou dočasně vypnuté.

## Mapa disku a Odinstalace

V Nástrojích otevři **Mapa disku** nebo **Odinstalace**. Oba nástroje mají společné záložky. Výběrem místního disku či složky spustíš čtení na pozadí. Tlačítko Zastavit ukončí skenování. Skenování soubory nemění. Můžeš stisknout Esc, přejít na jiný nástroj nebo skrýt QUANT do oznamovací oblasti. Sken poběží dál. V přehledu **Nástroje** klikni nahoře na probíhající sken nebo na **Zpět na mapu disku**. Zůstaneš ve stejné složce se stejným přiblížením nebo filtrem seznamu. Potvrzení smazání se zahodí. QUANT uchovává v paměti jeden sken do úplného ukončení aplikace nebo zahájení dalšího skenu. Paměť uvolníš kliknutím na cestu a volbou **Zahodit sken z paměti**.

- **Mapa** zobrazuje soubory a složky podle velikosti. Větší bloky ukazují vnořené složky podle dostupného prostoru. Kolečko přiblíží místo pod kurzorem, tažení posouvá mapu, procenta obnoví pohled. Levým tlačítkem otevři složku, pravým zobraz detail a další akce. Šipka vede o úroveň výš, cesta otevře výběr jiného disku. Po změnách spusť Obnovit.
- **Seznam** zahrnuje i prázdné nebo velmi malé položky. Hledej podle názvu v aktuální složce nebo přepni na 500 největších souborů z celého skenu. Detail umí otevřít umístění v Průzkumníku, zkopírovat cestu a přejít k související aplikaci, pokud ji lze určit.
- **Aplikace** načte klasické programy ze seznamu odinstalací Windows. Hledej podle názvu, vydavatele nebo cesty. Klikni na A – Z pro řazení podle velikosti. Znak ~ označuje odhad od vydavatele. Pomlčka znamená, že údaj není dostupný. U programů se známou instalační složkou lze její velikost změřit na mapě.

Mapa sčítá logické délky souborů. Kvůli kompresi, pevným odkazům a nepřístupným datům se součet může lišit od obsazené kapacity disku. Sken nemá pevný limit počtu položek. Potřebná paměť roste s počtem souborů. Windows může přístup k některým složkám odmítnout. Odkazy a přesměrování se nesledují. Rozbalením přehledu pod mapou zobrazíš prvních 50 nedostupných cest.

**Odinstalovat** nejprve zobrazí potvrzení. Pro rozpoznaný balíček MSI nebo samostatný odinstalační program ve složce aplikace spustí QUANT registrovaného průvodce. V ostatních případech otevře systémové nastavení, kde vybereš aplikaci ručně. Aplikace z Microsoft Store můžeš spravovat přes Všechny aplikace ve Windows.

Po dokončení průvodce zvol **Zkontrolovat znovu**. Po zmizení aplikace ze seznamu QUANT vyhledá stejně pojmenované složky v místních a cestovních datech uživatele a ve známých instalačních umístěních. Zkontroluj obsah každé složky před potvrzením přesunu do koše. Může obsahovat uložené hry a osobní data. Kontrola se týká poslední zahájené odinstalace v této relaci. Nezaručuje odstranění všech stop. QUANT sám nemaže klíče registru, ovladače ani služby.

## Třídění souborů (Auto Sorter)

1. Na kartě **Náhled** vyber Plochu, Stažené nebo vlastní složku. QUANT používá umístění plochy nastavené ve Windows. Prochází jen soubory v první úrovni. Vnořené složky, skryté a systémové položky, odkazy souborového systému, soubory dostupné jen online a rozpracovaná stahování vynechává.
2. V **Pravidlech** se použije první zapnutá shoda shora. Pořadí měň šipkami, kliknutím na název pravidlo upravíš nebo duplikuješ. V **Profilech** zkopíruješ aktuální pravidla pod vlastním jménem a můžeš mezi sadami přepínat.
3. Pro rodinné fotky zvol **+ Rodinné fotky**. Doplň části názvů, třeba rodina, výlet nebo jména lidí. QUANT nehledá osoby ve snímcích. Ostatní fotky zachytí níže položené pravidlo **Fotky**. Pro ruční rozdělení použij filtr a **Vlastní cíl pro filtr**. Zadej třeba Fotky/Rodina/2026.
4. Filtry přípon, názvů, minimální velikosti a stáří platí současně. Čárky oddělují alternativy. Výjimky můžeš definovat pomocí pravidla **Nechat shody na místě** před ostatními pravidly. Podle data poslední úpravy nebo přípony lze vytvářet vnořené složky.
5. Zobraz náhled. Hry se poznávají podle názvu a údajů spouštěče v zástupci. Rozdělení vždy zkontroluj. U jednotlivého souboru můžeš změnit cíl nebo zrušit zaškrtnutí. **Zkontrolovat** shrne všechny vybrané soubory i mimo aktuální filtr. Přesuny začnou až po potvrzení. Existující soubor se nepřepíše. U zástupců se přesouvá samotný zástupce.
6. Karta **Vrátit** obnovuje poslední dávku. Obsazené původní názvy nebo pozměněné soubory přeskočí. Po vyřešení konfliktu můžeš vrácení zopakovat. Historie zůstává na tomto PC. Při přesunu v synchronizované složce může změny synchronizovat i poskytovatel úložiště.

## Sdílení odkazem

Přetáhni jeden neprázdný soubor do nástroje **File link**. Po kliknutí na **Create link** zkopíruj jednorázový odkaz. Na zahájení má příjemce 30 minut. Nech QUANT spuštěný až do dokončení přenosu. Vypni automatické náhledy v chatu, aby odkaz nespotřeboval náhled místo příjemce. Sdílení můžeš ručně ukončit.

Data se streamují po částech přes veřejný [Piping Server](https://github.com/nwtgck/piping-server) na ppng.io. QUANT neomezuje velikost souboru. Spolehlivost a rychlost závisejí na síti a službě. HTTPS chrání jednotlivá spojení, server však může číst obsah a soubor získá první držitel odkazu. Nepoužívej pro citlivé soubory. Při přerušení vytvoř nový odkaz a přenos spusť znovu.

## Mixér aplikací a mikrofon

V **Mixéru aplikací** vyber výstup a spusť v aplikaci zvuk. Zelená část ovládá běžnou hlasitost Windows do 100 %. Bílá značka odděluje oranžové zesílení do 200 %. Číslo lze přepsat. Dvojklik na posuvník nastaví 100 %. Pokud mají dvě aplikace stejný název, odlišíš je podle čísla procesu.

Nad 100 % QUANT nechá hlasitost aplikace ve Windows na 100 % a přes WASAPI přimíchá až jednu další kopii zvuku procesu včetně jeho podprocesů. Příměs může mít krátké zpoždění nebo zkreslit hlasité špičky. Výsledek závisí na výstupu a systému. Zesílení funguje jen pro aktivní neztlumené aplikace s podporou procesního odposlechu. Při ztlumení, ukončení zvuku, přepnutí výstupu v mixéru nebo vypnutí QUANT příměs skončí. Nastavená hlasitost Windows zůstane.

V **Mikrofonu** na kartě **Hlasitost** ovládáš vstup Windows. Pokud ovladač podporuje zesílení, nastav ho posuvníkem nebo zadej hodnotu v dB. Desetinná čárka i tečka fungují. Změnu zesílení potvrď tlačítkem **Použít**. Do té doby zůstane aktivní hodnota **Nyní**. Odchod z nástroje neuložený návrh zahodí.

U mezihodnot QUANT zkombinuje stupeň zesílení mikrofonu s jemnějším snížením hlasitosti vstupu Windows. Před potvrzením ukáže výpočet v dB. Výsledek závisí na krocích ovladače. Systémová část platí pro všechny aplikace. Vyšší hodnoty můžeš zadat přímo do pole až do 999 999 dB. Část nad hardwarovým limitem se přidá jen v odposlechu a záznamech QUANT pro daný mikrofon. Extrémní hodnoty zvuk zkreslí, po dosažení limitu signálu už dál nezesílí. Ruční změna vstupu Windows nastaví nový výchozí bod pro další výpočet. Dolní posuvník do 200 % mění pouze mikrofon v záznamech a klipech QUANT. Používá zařízení ze sekce **Nástroje → Nahrávání → Zvuk**.

Na kartě **Odposlech** vyber sluchátka a stiskni **Poslechnout se**. Odposlech začíná na 20 %. Při mluvení sleduj ukazatel a zkus na kartě **Hlasitost** upravit zesílení. Tlačítko **Vypnout odposlech** je na obou kartách. Při změně zařízení, ztlumení mikrofonu, odchodu z nástroje nebo skrytí okna se odposlech zastaví. Při nahrávání zvuku počítače se do něj může dostat i odposlech.

## Přenos souborů

Připoj telefon a počítač ke stejné důvěryhodné síti. PC může být připojené kabelem. V nástroji **Přenos souborů** vyber místní IPv4 adresu. Pro odeslání do telefonu přidej soubory tlačítkem nebo přetažením. Pro samotný příjem nech výběr prázdný.

Klikni na **Spustit sdílení**, načti QR kód fotoaparátem telefonu a otevři odkaz v prohlížeči. I za běhu přidávej soubory tlačítkem nebo přetažením do nástroje. Seznam na telefonu se sám obnoví. Křížek nebo **Odebrat vše** zastaví nabídku pro další stažení. Už zahájená stahování mohou doběhnout. V telefonu můžeš odesílat dvě položky souběžně, průběžně přidávat další do fronty a zbývající přenosy zrušit. Přijaté soubory najdeš ve složce **Phone** uvnitř složky výsledků. Stejné názvy se číslují. Z telefonu lze poslat nejvýše 2 GB na soubor a celkem 8 GB za relaci.

Přenos používá místní nešifrované HTTP. Kdokoli s odkazem a síťovým přístupem může poslat soubor a stáhnout výběr. Nech stránku telefonu otevřenou. Sdílení i nedokončené přenosy skončí za 15 minut, stiskem **Ukončit** nebo zavřením okna QUANT. Tlačítko **Obnovit čas na 15 minut** prodlouží relaci se stejným QR kódem a zachová vyčerpanou část limitu.

Přepnutí nástroje a minimalizace standardně sdílení také ukončí. Pro jednu relaci můžeš zaškrtnout **Přenášet i při přepnutí nebo minimalizaci**. Z jiného nástroje se pak vrátíš kliknutím na odpočet nahoře nebo tam přenos rovnou ukončíš. Při potížích ověř adresu, přístup QUANT v bráně firewall pro soukromou síť a zda router neizoluje zařízení v síti pro hosty.

## Práce s nástroji

Tlačítkem **+** vedle názvu nástroje nebo Ctrl+T otevřeš další nástroj v nové kartě. Stejně funguje Ctrl a kliknutí, prostřední tlačítko myši nebo pravé tlačítko na kartě nástroje v nabídce. Každá karta si drží svoje vstupy, výsledek i běžící úlohu. Přepínáš je kliknutím nebo Ctrl+Tab, pořadí změníš tažením a kartu zavřeš křížkem, prostředním tlačítkem nebo Ctrl+W. Zavření zruší její běžící úlohu. Najednou může být otevřeno 8 karet, každý nástroj jednou. Přenos do mobilu, mikrofon a další živé nástroje se při přepnutí karty zastaví stejně jako při odchodu z nástroje.

Vlajka vedle hvězdičky otevře formulář pro vybraný nástroj. Na kartě **Hlášení** popiš chybu a kroky k jejímu zopakování. **Pokračovat na GitHub** předá popis, název a identifikátor nástroje, verzi QUANT a označení Windows x64 do předvyplněného formuláře na GitHubu. Nepiš do něj osobní údaje. Přihlas se, zkontroluj text a potvrď vytvoření veřejného hlášení. Ponech v názvu předponu `[QUANT]`, aby GitHub přiřadil hlášení správci. Stav najdeš v [GitHub Issues](https://github.com/noqter/QUANT/issues).

**Soukromá poznámka** slouží pouze pro tento počítač. Červená vlajka znamená uloženou poznámku nebo chybějící součást.

V převodníku vybereš formát z mřížky nebo jej najdeš podle přípony. Delší seznamy mají vlastní hledání. Klávesou Esc nebo kliknutím mimo výběr se vrátíš do nástroje.

Ve výběru barvy nastav odstín na duhovém pásu a vyber sytost a jas v barevné ploše. Můžeš také zadat HEX nebo upravit RGB. Vlevo nahoře z dvojice vzorků je původní barva, vpravo nová. Kliknutím na původní vzorek obnovíš výchozí barvu. Změnu potvrď tlačítkem **Použít**.

V nástroji Kapátko klikni na pixel. Kolečkem přibližuj u kurzoru, tažením posouvej fotku a šipkami měň výběr po jednom pixelu. Pro zobrazení celé fotky klikni na procenta. Při větším přiblížení se zobrazí mřížka. Přesné souřadnice nastavíš v polích X a Y. Tlačítko HEX zkopíruje hexadecimální kód, kliknutí na vzorek zkopíruje RGB. Obrázek můžeš vyměnit nebo odebrat bez smazání z disku.

Při výběru snímku videa použij časovou osu nebo zadej čas v sekundách. Po krátké prodlevě uvidíš náhled. Výsledný PNG se uloží až po potvrzení. Kliknutí na hotový soubor ho označí v Průzkumníku.

## Autoklikr

Na kartě **Body** zvol **Vybrat body**. Najeď na cíl a stiskni F7. U kurzoru uvidíš souřadnice, počet bodů a potvrzení. F6 nebo Esc dokončí výběr. Dalším výběrem můžeš body přidat až do celkového počtu 100. Šipky mění pořadí, křížek odebere konkrétní bod. Číslo v ms nastavuje prodlevu po daném bodu.

Na kartě **Nastavení** vyber tlačítko myši, dvojklik, prodlevu, počet cyklů a odpočet. Novou prodlevu můžeš přenést na všechny body. Bez bodů autoklikr kliká u kurzoru. Nula cyklů znamená běh až do zastavení. Po stisknutí **Spustit** přesuň kurzor nebo okno QUANT mimo cíle. F6 nebo Esc klikání zastaví. Připomene to i proužek nahoře na obrazovce, kliknutí jím projdou. Místo F6 si v nastavení můžeš zvolit jinou klávesu.

## Anti screen share

Po zapnutí dostanou snímky, záznamy a sdílení obrazovky jen černou plochu. Ty vidíš obrazovku normálně a myš i klávesnice fungují dál. Platí to i pro klipy a záznamy v QUANT. Vypneš ho klávesou F6, tlačítkem nebo z ikony u hodin. Kamera nebo telefon namířený na monitor obraz zachytí. Hra v režimu celé obrazovky může krytí překrýt.

## Barvy monitoru

Na kartě **Profily** vyzkoušej **Tmavé scény** pro rozlišení detailů ve stínu, **Živé barvy** pro výraznější sytost nebo **Večer** pro teplejší obraz. Předvolby se použijí kliknutím. Vlastní profil vyber v seznamu a stiskni **Použít profil**. Změny na monitoru se ukládají odděleně od pojmenovaných profilů. Přepsání i smazání profilu vyžaduje potvrzení.

Na kartě **Obraz** zvedni stíny a případně stáhni světla. Teplota posouvá obraz od studeného k teplému. Živost používá podporovaný ovladač NVIDIA. Přídavná sytost používá celoobrazovkový filtr Windows a je dostupná jen s jedním připojeným monitorem. **RGB** umožňuje změnit jas, kontrast a gamu společně nebo zvlášť. Na číselné pole můžeš kliknout a hodnotu napsat. Posuvníky se použijí po puštění. **Vrátit změnu** vrátí poslední úpravu, **Výchozí** obnoví neutrální hodnoty QUANT.

Úpravy platí pro obrazovku včetně plochy. Při zamčené gama křivce používá QUANT na jednom monitoru přibližný filtr. Výsledek závisí na ovladači, nastavení HDR a režimu hry. Ve hře může pomoci bezrámečkové okno.

## Mobilní nástroje na domácí Wi-Fi

1. Připoj obě zařízení ke stejné důvěryhodné síti. V QUANT otevři požadovaný nástroj a vyber soukromou IP počítače. Pokud Windows požádají o přístup k síti, použij pouze svoji soukromou síť.
2. Vytvoř QR kód, naskenuj jej fotoaparátem telefonu a otevři v běžném prohlížeči. Nikomu QR ani adresu neposílej. Standardně se pro každou relaci generuje vlastní certifikát HTTPS, takže telefon může zobrazit upozornění. Ověř adresu a otisk SHA-256. Pokud identitu nemůžeš ověřit, nepokračuj.
3. Porovnej šestimístný kód na PC a telefonu a potvrď připojení v QUANT. Je povolený jediný telefon a jen funkce vybraného nástroje. Přenos probíhá přímo v místní síti.
4. Nech stránku telefonu otevřenou. PC můžeš přepnout do hry. Tlačítko Stop, křížek v QUANT nebo odchod z nástroje relaci ukončí. Při ztrátě spojení se ukončí asi za 20 sekund, Portal počká až tři minuty. QR čeká na spojení 3 minuty, celá relace trvá nejvýše dvě hodiny. Po odpojení vygeneruj nový QR kód.

QUANT si pamatuje zvolenou místní adresu pro mobilní nástroje i přenos souborů, číslo obrazovky, výstup virtuálního mikrofonu a jeho hlasitost. Před sdílením obrazovky zkontroluj její číslo, zvlášť po změně monitorů.

**Rychlejší párování** zapneš volbou **Stejný odkaz pro mobilní nástroje**. Naskenuj QR jednou a stránku si v telefonu přidej do záložek. Příště na PC vyber jeden z šesti nástrojů níže, klikni na **Spustit párování** a na telefonu otevři záložku. Při stejné IP používají všechny stejnou adresu na portu 47658. Prohlížeč si může uložit náhodný identifikátor a QUANT si zapamatuje jeho otisk. I když jej pozná, nový kód ověř a potvrď při každém připojení. Prohlížeč si u tohoto odkazu může pamatovat rozlišení a přední či zadní kameru. Při změně IP ulož novou záložku. Vypnutím volby odkaz zrušíš a vrátíš se k jednorázovému QR kódu. **Přenos souborů** vždy používá vlastní jednorázový odkaz.

Některé prohlížeče vyžadují pro kameru a mikrofon důvěryhodné HTTPS. Máš-li vlastní serverový certifikát, kterému telefon důvěřuje a který obsahuje zvolenou IP v SAN, QUANT načte dvojici %APPDATA%\QUANT\mobile-cert.pem a mobile-key.pem. Soukromý klíč chraň a na telefon ho nekopíruj. Veřejná Wi-Fi nebo izolace klientů mohou spojení blokovat.

- **Virtuální mikrofon** přenáší řeč z telefonu do přehrávacího zařízení na PC. Vyber sluchátka pro poslech nebo virtuální audio kabel pro hry. Na telefonu stiskni Spustit a povol mikrofon.
- **Virtuální kamera** přenáší obraz z přední nebo zadní kamery. Po spárování spusť kameru na telefonu a v QUANT zkopíruj URL pro OBS. V OBS Studio přidej zdroj Prohlížeč, vlož URL a nastav například 960 × 540. Spusť virtuální kameru OBS a v cílové aplikaci vyber OBS Virtual Camera. Telefon nabízí 360p, 540p a 720p s cílem 30 snímků za sekundu. Volba určuje horní mez rozlišení. Pokud obraz vypadává, sniž rozlišení a zkontroluj údaj FPS. Adresa je dostupná jen na tomto PC a po každém novém připojení se změní.
- **Vzdálený touchpad** umožňuje pohyb, kliknutí, podržení pro pravé tlačítko, rolování, ovládání médií, přepínání snímků prezentace a psaní textu do aktivního okna. Tlačítko ⌫ maže na PC před kurzorem a při podržení mazání opakuje. Del maže za kurzorem. Šipky vlevo a vpravo posouvají kurzor. Aplikace se zvýšenými právy nemusí reagovat.
- **Sdílená schránka** přenáší běžný text do 64 KiB včetně případných hesel. Předem vyčisti schránku. Na telefonu klepni na Kopírovat nebo text označ. Spodní pole odešle text na PC a přepíše schránku. Před kopírováním citlivých údajů relaci ukonči.
- **Virtuální displej** přenáší vybraný monitor formou náhledu. Pro další pracovní plochu je potřeba již existující druhý fyzický či virtuální monitor v režimu Rozšířit. Samotný QUANT nový monitor nepřidává. Zpoždění obrazu závisí na rychlosti sítě a PC.
- **Wi-Fi reproduktor** přehrává na telefonu zvuk výchozího výstupu PC včetně oznámení. Po spárování klepni na Přehrát. Změnu výchozího zařízení proveď před vytvořením relace.

## Měnič hlasu s AI (AI Voice Changer)

V režimu **Efekty** vyber fyzický mikrofon a sluchátka. Vyzkoušej předvolbu nebo nastav půltóny a barvu. AI potlačuje šum přes nnnoiseless, samotnou výšku a barvu mění zvukové efekty. Pro změnu nastavení zastav přenos.

**AI · w-okada** připojí lokální server w-okada Voice Changer přes HTTP na 127.0.0.1. Spusť vlastní kompatibilní server s načteným hlasovým modelem, nastav mono 48 kHz na vstupu i výstupu a zadej port. Je vyžadováno rozhraní POST /test s changedVoiceBase64, které některá vydání nemají. QUANT odesílá bloky 6 144 vzorků PCM16. Zpoždění a přirozenost závisí na modelu a výkonu PC. Server ani model se s QUANTem nedodávají.

Pro použití v Discordu a hrách potřebuješ virtuální audio kabel. Například u VB-CABLE vyber v QUANT jako výstup **CABLE Input**, v cílové aplikaci jako mikrofon **CABLE Output**. Systémový výstup ponech na sluchátkách. QUANT neinstaluje žádné ovladače. Odchod z nástroje ukončí přenos.

## Přesný výběr oblasti

Živé OCR i překladač používají stejný výběr na obrazovce a na snímcích. Tažením levým tlačítkem označ oblast, uvnitř výběru ji posuň a za roh změň velikost. Shift a tažení začnou nový výběr i uvnitř původního. Kolečko přiblíží místo pod kurzorem. Pravým nebo prostředním tlačítkem posunuj přiblížený obrázek. Pro posun můžeš také podržet mezerník a táhnout levým tlačítkem.

Kliknutím na procenta zobrazíš celý obrázek a ponecháš výběr. Tlačítko **Celý** vybere celý snímek. Tlačítko **Upravit** otevře editor přes celé okno. X a Y označují vzdálenost od levého horního rohu snímku. Hodnoty můžeš přepsat nebo měnit tažením. Šipky posouvají výběr po jednom pixelu. **Hotovo** potvrdí výběr, **Zrušit** nebo Esc ho vrátí do původního stavu. U snímků větších než 4096 pixelů na delší straně se pracuje se zmenšenou kopií.

## Živý překladač

Otevři **Nástroje → Živý překladač** (Tools → Live Translator). Vyber jazyk originálu nebo automatickou detekci a jazyk výsledku. Šipky mezi jazyky otočí směr překladu.

- **Obrazovka** umožňuje vybrat monitor a vyfotit jej ihned nebo s třísekundovým odpočtem. Tažením ohranič řádky chatu. Tlačítko **Přeložit** přečte výřez jednou. **Živě** překládá změny a může je zobrazit v titulcích nad hrou. Pro titulky používej okno nebo bezrámečkový režim hry. Minimalizace zachová živý režim. Stop, křížek nebo odchod z nástroje jej ukončí.
- **Odpověď** nabídne obrácený směr překladu podle zvoleného nebo rozpoznaného jazyka. U krátkých zpráv je spolehlivější nastavit jazyk ručně. Můžeš sem přepnout i při živém překladu. Napiš zprávu, přelož ji a klikni na **Kopírovat překlad**. Do hry ji vlož ručně. Překladač zprávy sám neodesílá.
- **Snímek** přijímá obrázek ze souboru, přetažením nebo tlačítkem pro vložení ze schránky po Win + Shift + S. Výřez můžeš před překladem změnit.

Obraz a jeho rozpoznávání zůstávají na PC. Pro překlad musíš v každé relaci povolit odesílání textu službě Google. Při živém překladu se odesílají změny automaticky. Běžné přezdívky na začátku řádku, například [Team] Alex, se aplikace snaží před překladem oddělit a potom je vrátit. Nejde o anonymizaci. Vybírej pouze chat, bez hesel, kódů a soukromých údajů. QUANT používá neoficiální rozhraní bez API klíče, jeho dostupnost není zaručena. Limit je 1 200 znaků, u delšího rozpoznaného textu se překládá konec. Výsledek závisí na jazycích OCR nainstalovaných ve Windows, velikosti a kontrastu písma. Pro živý překlad nech sledovanou oblast odkrytou.

## Živé OCR (Live OCR)

Vyber monitor, případně odpočet pro přepnutí okna, a vyfoť obrazovku. V náhledu táhni přes text. **OCR** zkopíruje text z výřezu. **Živě** průběžně snímá stejnou oblast i při minimalizaci a při změně kopíruje text do schránky. Číslo vedle Live ukazuje počet zpracovaných snímků. Nový výřez vybereš po zastavení. Okno QUANT přesuň mimo čtenou oblast. **PNG** uloží vybraný výřez do knihovny. Rozpoznávání používá lokální jazykové balíčky OCR systému Windows.

## Nahrávání, klipování a zkratky

V **Nástrojích** je **Nahrávání** pro souvislý záznam a **Klipování** pro uložení posledních sekund. Položka **Záznam** v boční nabídce se objeví pouze při souvislém nahrávání. Oba nástroje sdílejí zdroj a zvuk, kvalitu videa má každý vlastní: klipy běží pořád, proto mají výchozí lehčí nastavení (1080p, 60 FPS, 12 Mb/s). V **Nahrávání → Video** jde zvolit rozlišení až 4K: menší obrazovku QUANT zvětší, takže YouTube video zpracuje lepším kodekem. Volba **Barvy jako na monitoru (4:4:4)** uloží barvu pro každý pixel (HEVC, vyžaduje NVIDIA GTX 16 nebo novější). Při spuštění záznamu s jinou kvalitou se kodér přepne, historie klipů začne znovu.

Na kartě **Video** při snímání monitoru najdeš volbu **Vynechat QUANT z nahrávky**. Ve výchozím stavu je zapnutá. Hlavní okno můžeš během snímání používat. Pokud ho chceš nechat otevřené, vypni v Nahrávání také **Při spuštění skrýt do lišty** a klikni na **Použít nastavení**. Okno se skryje jen v souboru, který právě nahráváš. Snímky obrazovky (Win+Shift+S) a sdílení obrazovky v jiných aplikacích okno uvidí i při běžícím bufferu. Klip z bufferu může QUANT obsahovat. Po ukončení nahrávání se okno do záběru vrátí.

Profil **Hraní** používá nejvýše 1080p při 60 FPS a 16 Mb/s. U nahrávání vypne pevné FPS. Pro nižší zátěž vyber **Úsporné** (720p při 30 FPS). Profily **Úsporné**, **Hraní** a **Vyvážené** používají 4:2:0 i po přechodu ze starší verze. Pro barevný text v 4:4:4 vyber **Detaily** a zapni **Barvy jako na monitoru**. Tento režim zvyšuje nároky na GPU. QUANT běžně vynechává stejné snímky a zachovává jejich délku. Pokud střihový program vyžaduje opakování snímků, zapni **Pevné FPS pro střih**. V nabídce **Klipování → Paměť → Pokročilé nastavení** můžeš zapnout **Úsporné klipy** s limitem 15 FPS a 5 Mb/s.

**Nahrát hlas** vybere mikrofon, ukáže úroveň a nahraje komentář jako WAV 48 kHz do složky Voice. Tlačítko **Smazat** přesune poslední záznam do koše. **Doladit automaticky** poslouchá 5 sekund řeči a nastaví zesílení i potlačení šumu. Dále jde zapnout odstranění hučení a vyrovnání hlasitosti. Klávesy nastav v **Nastavení → Zkratky** a potvrď tlačítkem **Použít nastavení**.

Nad položkou Nastavení vidíš aktivní klipy nebo čas nahrávání. Kliknutím otevřeš **Nastavení → Aktivita**. Můžeš zastavit nahrávání, pozastavit klipy nebo nastavit samostatné ukazatele na monitoru. Červená časomíra je ve výchozím stavu zapnutá pouze pro souvislý záznam. Ukazatel klipů je volitelný. Při souběhu má časomíra přednost. Pokud potřebuješ pevný časový limit, nastav ho před zahájením nahrávání v **Nahrávání → Video**. Ukazatele nad hrou nemusí být vidět v exkluzivním režimu celé obrazovky.

## Uložení klipu

Po spuštění se automaticky začne plnit historie posledních 30 sekund. Při prvním spuštění nebo po změně zdroje lze uložit jen dobu, která už uplynula. Záznam celého monitoru a zvuku počítače se průběžně přepisuje v paměti. Mikrofon je ve výchozím nastavení vypnutý.

- Pro uložení použij svoji zkratku nebo pravým tlačítkem na ikonu u hodin vyber **Uložit klip**. Na čisté instalaci je výchozí zkratka Ctrl+Alt+F10. Uložené klipy najdeš v **Knihovně**.
- Na kartě **Nástroje → Klipování → Paměť** vyber délku. Předvolby se použijí ihned. Kliknutím na zkratku můžeš nastavit novou a potvrdit ji tlačítkem **Použít nastavení**. Pokročilé volby umožňují změnit limit paměti i způsob zpracování videa.
- Přepínač na kartě **Start** nebo výchozí zkratka Ctrl+Alt+F8 pozastaví klipy do dalšího spuštění. Pro trvalé vypnutí automatického klipování vypni **Nastavení → Klipy po spuštění**. Křížek okno pouze skryje. Aplikaci vypneš přes **Ukončit** v nabídce u hodin.
- Pro souvislé nahrávání použij **Spustit záznam** nebo výchozí Ctrl+Alt+F9. Přepnutí režimu nebo zdroje může historii klipů vyprázdnit. Při nahrávání do souboru je potřeba před změnou videa záznam zastavit.
- Pokud zvolíš konkrétní okno místo monitoru, po restartu ho vyber znovu. Windows může použít jeho původní identifikátor pro jinou aplikaci.

## Knihovna a přehrávání

Náhledy obrázků a videí se načítají postupně. První nabídka filtruje klipy, záznamy, ostatní videa, obrázky a zvuk. Druhá řadí podle času, názvu či velikosti. Lupa hledá v názvech. QUANT pozná své klipy a záznamy podle názvu nebo složky, takže přejmenování je nepřesune mezi ostatní videa. Náhledy se ukládají do %APPDATA%\QUANT\thumbs.

**Otevřít složku** otevře nastavený výstup. Ikona složky v řádku označí příslušný soubor v Průzkumníku. Tužka změní název a zachová příponu. Šipka nahoru zkopíruje soubor do schránky Windows. Vlož ho přes Ctrl+V do aplikace podporující přílohy. QUANT sám nic neodesílá. Koš vyžaduje potvrzení.

Více souborů vybereš zaškrtnutím na náhledu nebo přes Ctrl + kliknutí. Shift + kliknutí vybere rozsah, Ctrl+A všechny zobrazené soubory a Esc výběr zruší. Lišta dole pak vybrané soubory najednou zkopíruje, exportuje do zvolené složky nebo přesune do koše. Export stávající soubory nepřepíše.

Kliknutím na náhled nebo název otevřeš přehrávač. Mezerník přepíná přehrávání, šipky posouvají čas o 5 sekund, F11 přepíná celou obrazovku a Esc se vrací zpět. Nůžky otevřou nastavení výřezu. Nový výřez se uloží jako samostatný soubor.

Zkratka pro klip funguje i s přidrženým Shiftem nebo Ctrl. Při změně režimu monitoru se snímání obnoví a historie se začne plnit znovu. Chráněný obsah a některé hry v exkluzivním režimu nemusí Windows zpřístupnit. V takovém případě zkus hru v bezrámečkovém okně.

## Snímek obrazovky

**Snímek obrazovky** zmrazí plochu a nechá tě vybrat. Tažením označíš oblast, kliknutím vezmeš okno pod kurzorem a Enter uloží celou obrazovku. Šipky posouvají kurzor po jednom pixelu. **C** zkopíruje barvu pod kurzorem jako HEX, Esc nebo pravé tlačítko výběr zruší. Snímek se zkopíruje do schránky a uloží jako PNG do složky Images. Obojí jde vypnout. Zkratku nastavíš přímo v nástroji nebo v **Nastavení → Zkratky**. Výchozí je prázdná.

## Vzhled a chování

V **Nastavení → Vzhled** změníš barvu, rychlost animací, stránku po otevření, pořadí nástrojů a roh i krytí ukazatele záznamu. Tlačítko **Výchozí vzhled** vrátí původní stav. Nástroj skryješ pravým tlačítkem v nabídce, hledání ho najde i potom.

V **Klipování → Paměť** můžeš nastavit **FPS mimo hru**. Mimo hru a celou obrazovku pak QUANT ukládá méně snímků a šetří grafiku. Nahrávání se to netýká. **Název hry v názvu souboru** přidá ke klipům a záznamům jméno aplikace v popředí.

## Nastavení a soubory

V **Nastavení** lze změnit spouštění po přihlášení do Windows. Při tomto startu se QUANT otevře v oznamovací oblasti. Ctrl+K hledá nástroje, Ctrl+M přepíná malé a velké okno.

Předvolby jsou v %APPDATA%\QUANT. Při přechodu z Vectra Native se zachová původní složka výsledků. Na čisté instalaci je výchozí složka Downloads\QUANT. Výsledky se třídí do podsložek Clips, Recordings, Voice, Videos, Audio, Images a Phone. Starší soubory QUANT se do nich přesunou při spuštění. Knihovna umí rozpoznat i starší názvy klipů. Přesun souboru do koše vyžaduje potvrzení. Soukromé poznámky se do veřejných hlášení nepřidávají.

## Obnovení snímání

Pokud Windows při zamknutí nebo přepnutí relace dočasně odmítne přístup k ploše, QUANT počká a po obnovení přístupu k monitoru znovu spustí snímání. Záznam se při přerušení může rozdělit do více souborů. Chráněná plocha se nenahrává. Pokud Windows odmítne přístup ke konkrétnímu oknu nebo enkodéru, ověř vybraný zdroj, oprávnění a nastavení enkodéru.

## Vývoj

Po klonování repozitáře a instalaci [QUANT 1.24.0](https://github.com/noqter/QUANT/releases/tag/v1.24.0) spusť v kořeni projektu následující příkazy. Skript převezme jen potřebné nástroje z instalace a ověří každý soubor podle **tools.sha256**. Máš-li přenosný ZIP, můžeš místo přepínače **-Installed** použít **-Archive** s cestou k ZIPu.

```powershell
.\restore-tools.ps1 -Installed
.\sestavit.ps1
.\QUANT.exe --check-package
```

Pro samotné ověření zdrojů stačí na Windows s vývojovými nástroji spustit `cargo check --locked --all-targets`. Automatická kontrola na GitHubu nezapíná kameru, mikrofon ani snímání obrazovky.

Po sestavení vytvoříš přenosný ZIP skriptem ./portable.ps1. Parametr --check-package ověří přiložené nástroje bez spuštění nahrávání. Při úspěchu vrátí proces kód 0.

Použij stable Rust MSVC, Visual Studio C++ Build Tools a Windows SDK. Sestavení spustíš v PowerShellu přes ./sestavit.ps1 a místní testy přes ./sestavit.ps1 -Test. Testy včetně NVENC, Media Foundation a snímání plochy spustíš příkazem cargo test --release --locked --bin QUANT -- --include-ignored --test-threads=1.

Rozhraní v Rustu používá egui a eframe s OpenGL. Lokální kopie eframe 0.31.1 ve vendor obsahuje licenci MIT a úpravy pro čekání na události a skrytý start. Klipy i ruční záznam běží celé uvnitř aplikace bez ffmpeg: obrazovku snímá DXGI duplikace, okno Windows.Graphics.Capture, grafická karta převádí obraz do NV12 a kóduje ho NVENC nebo kodér Media Foundation (AMD, Intel, nebo softwarový kodér Windows). MP4 zapisuje Media Foundation. Přehrávač vyžaduje Windows Media Foundation a dostupné systémové kodeky. FFmpeg zůstává jen pro stahování a převodní nástroje. Licence FFmpeg a ONNX Runtime jsou v tools, licence hlavičky NVENC v src/native/nvEncodeAPI.h.
