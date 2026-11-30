# Jegyzetarchíváló Portál – AWS Telepítési és Üzemeltetési Útmutató

## Architektúra áttekintés
* **Frontend (`frontend`):** Nginx konténer a `80`-as porton, amely kiszolgálja a statikus felületet, és a `/api/*` útvonalat továbbítja a FastAPI backendnek.
* **Backend (`api`):** Python + FastAPI alkalmazás (`8000`-es porton belül), amely kezeli a jegyzetek metaadatait (PostgreSQL), valamint S3 Presigned URL-eket generál a feltöltéshez és letöltéshez.
* **Adatbázis:** Amazon RDS for PostgreSQL.
* **Fájltárolás:** Amazon S3 (PDF objektumok tárolása).
* **Forgalomelosztás:** Application Load Balancer (ALB) a `80`-as porton, `/api/health` healthcheck végponttal.

---

## Előfeltételek AWS oldalon
1. **EC2 IAM Role:** Az EC2-példányhoz (vagy Auto Scaling Group launch template-hez) csatolt IAM Role rendelkezzen jogosultsággal az adott S3 bucketre (`s3:PutObject`, `s3:GetObject`, `s3:DeleteObject`). Így nem szükséges statikus AWS access/secret kulcsokat tárolni a konténerben.
2. **Security Groupok:**
   * **ALB Security Group:** bejövő `80` (és opcionálisan `443`) port nyitva a felhasználók felé.
   * **EC2 Security Group:** bejövő `80`-as port engedélyezve az **ALB Security Groupból**.
   * **RDS Security Group:** bejövő `5432`-es port engedélyezve az **EC2 Security Groupból**.
3. **Adatbázis séma:** Az RDS PostgreSQL adatbázisban futtassátok le a `backend/db/init.sql` szkriptet a `notes` tábla létrehozásához.
4. **S3 CORS beállítás:** Mivel a böngésző közvetlenül a generált Presigned URL-re tölt fel (`PUT`) PDF-et, az S3 bucket **CORS** szabályában engedélyezni kell a forrás-origint (az ALB / domain címét) és a `PUT`, `GET`, `HEAD` metódusokat.

---

## Indítás EC2-n (`docker-compose.aws.yml`)

1. Klónozzátok a repót az EC2-példányra, és lépjetek be a projekt gyökérmappájába:
   ```bash
   git clone <REPO_URL> jegyzet-portal
   cd jegyzet-portal