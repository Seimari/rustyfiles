# rustyfiles ja Resurssienhallinta SMB-jaoilla

Aja STRIXin omassa Windows 11 -istunnossa 64-bittisellä PowerShell 7:llä. K: ja T: pitää olla liitetty SMB-jakoihin samalla käyttäjällä. Pidä työpöytä auki ja vältä näppäimistön ja hiiren käyttöä UI-mittausten aikana. Sulje muut rustyfiles-ikkunat ja poista käytöstä mahdollinen Explorer-ikkunoiden kaappaus ennen ajoa.

## Ajo

1. Käytä STRIXillä erillistä feat/remote-windows-search-työpuuta. Tarkista ja sovella patch siellä. Suorita git-komennot työpuun juuressa ja vaihda esimerkkipolut.

       git apply --check C:/bench/rustyfiles-network-bench.patch
       git apply C:/bench/rustyfiles-network-bench.patch

2. Osoita ExePath saman revision valmiiseen release-versioon. Jos tarvitset uuden sovellusbuildin, aja työpuun juuressa:

       pwsh -NoProfile -File C:/Obsidian/Claude/90-System/scripts/heavy.ps1 cargo build --release -p rf-app --bin rustyfiles

3. Avaa STA-istunto komennolla pwsh -NoProfile -STA ja käynnistä siinä:

       .\Run-Benchmark.ps1 -RepoPath 'D:\src\rustyfiles' -ExePath 'D:\src\rustyfiles\target\release\rustyfiles.exe' -LocalRoot 'D:\rf-vertailu-data' -ShareRoots 'K:\','T:\' -SearchRoots @{'K:'='\\server1.example.local\Data'; 'T:'='\\server2.example.local\Data'}

   SearchRoots on valinnainen. Anna oikeat FQDN-UNC-polut, jos asemaliitokset käyttävät lyhyitä palvelinnimiä. Molemmat hakumoottorimittaukset käyttävät samaa annettua UNC-polkua. Käyttöliittymä ja tiedostotoiminnot käyttävät asemakirjaimia. Voit rajata ajoa esimerkiksi parametrilla -Stages Search tai -Stages SearchUi,Launch. Skripti kääntää rf-win-testibinaarin heavy.ps1:n kautta ennen ajanottoa.

Varaa molempien jakojen täyteen ajoon noin **153 GiB vapaata paikalliselta NVMe-levyltä** ja noin **18 GiB vapaata kummaltakin jaolta**. Syötteet, paikalliset lataukset ja asetukset jäävät ajokohtaiseen paikalliskansioon, koska automaattiset tiedostopoistot on rajattu testijakoihin. Tulokset tallentuvat ResultsRoot-parametrin alle, oletuksena results-kansioon. CSV tallentuu mittaus kerrallaan, Markdown lopussa ja raakadata native.log-tiedostoon.

Skripti kieltäytyy käyttämästä olemassa olevia K:\_rf-vertailu- ja T:\_rf-vertailu-kansioita. Se tarkistaa ennen poistoja kohdepolun, asemaliitoksen, ajon omistustunnisteen ja reparse pointit. Älä vaihda asemaliitoksia tai muokkaa testipuita ajon aikana. Tavallinen lopetus siivoaa ajon omistamat jakokansiot. Pakotetun keskeytyksen tai SMB-virheen jälkeen kansio voi jäädä jaolle tarkistettavaksi.

## Mittaus

| Koe | Ajanotto ja tarkistus |
|---|---|
| Hakumoottori | wsearch_remote_live ja PowerShellin ADODB/OLE DB lukevat saman AQS-kyselyn tuottamaa etäindeksiä. SQL:ssä on palvelimen SystemIndex ja jaon SCOPE. Mitataan ensimmäinen rivi tai erä, koko rajatun tulosjoukon luku ja osumat. Kummankin raja on 200. Paljaat Kardex- ja 14691*-haut käyttävät Windows Searchin oletuskenttiä. sisältö:Kardex riippuu asiakkaan AQS-kielestä ja palvelimen sisältöindeksistä. |
| Explorerin hakunäkymä | UI Automation löytää Ctrl+E:llä kohdistetun hakukentän ja havaitsee tuloslistan Enterin jälkeen. Valmistumisarvio syntyy, kun ensimmäinen näkyvä rivi ja Shellin tulosmäärä pysyvät samoina 3 s ilman näkyvää etenemispalkkia. Arvio sisältää 3 s odotuksen. Tyhjä tai epävakaa lista jää osittaiseksi havainnoksi. GPUI:sta tarkistetaan, näkyykö tiedostolista UIA:ssa. Rustyfilesin haku-UI jätetään pois ilman todennettua tulosnäkymän siirtymää ja valmistumissignaalia. |
| Kopiointi | Yksi satunnaisdatalla täytetty 8 GiB tiedosto sekä 20 000 satunnaisdatatiedostoa 100 kansiossa. Pienen aineiston koot ovat 4–64 KiB, siemen 14691. Sama aineisto kopioidaan kerran kullekin jaolle. Tyhjään kohteeseen kopiointi mitataan molempiin suuntiin rustyfilesin tuotantopolulla (CopyFile2, verkkopolulla kaksi säiettä) ja Shellin synkronisella IFileOperationilla. Tiedostomäärä ja tavut tarkistetaan ajanoton jälkeen. |
| Pysyvä poisto | Tuore B-puu jaolla joka mittaukselle. Rustyfilesin rinnakkainen poistopolku ja Shellin IFileOperation ilman roskakori- tai vahvistuslippuja. Ajanoton jälkeen varmistetaan puun puuttuminen. |
| Käynnistys ja juuren avaus | Nykyisen rf-win-nopeustestin measure_launch ajaa ohjelman ensin tyhjään paikalliskansioon ja erillisissä kokeissa K:\- ja T:\-juuriin. Ensimmäinen aika on uuden ikkunan ilmestyminen. Kokonaisaika on viimeinen kuvanmuutos ennen 500 ms vakaata jaksoa. Ikkuna tunnistetaan prosessin ja koon perusteella. Explorer voi käyttää työpöydän valmista prosessia. Rustyfiles avataan eristetyllä profiililla uutena prosessina. |

Molemmat moottorit ajetaan kussakin kokeessa ensin kerran ja sitten kolmesti lämpimänä. Sovellusjärjestys vuorottelee. Varsinaisen kylmäkäynnistyksen todentaminen edellyttäisi erikseen hallittua asiakas- ja palvelinvälimuistia. Tässä ensimmäinen näyte kertoo ensimmäisen ajon kyseisessä kokeessa. Ennakkovalmistelu, SMB-välimuistit, indeksointi ja Defender voivat vaikuttaa tuloksiin. Kopioinnin aika päättyy API:n ilmoittamaan valmistumiseen. Palvelimen pysyvälle medialle kirjoittumista ei erikseen mitata.

Markdown-raportti kirjaa CPU:n, verkkosovittimien linkkinopeudet, SMB-murteet, Defenderin tilan sekä lämpimien näytteiden mediaanin ja vaihteluvälin. Käytä CSV:tä virheiden, osittaisten havaintojen ja ensimmäisten näytteiden tarkasteluun.
