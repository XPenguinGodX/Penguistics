# Penguistics

A civic pipeline for road damage. Civilians report potholes with a photo and a
location from **penguistics.com** (web or Android). An image model validates each
photo, the report is routed to the city that owns the road, and city staff review,
schedule, and close reports on **city.penguistics.com**, including optimized repair
routes with UDOT road advisories.

| Part | Folder | Tech |
| --- | --- | --- |
| Backend | `Backend/` | AWS SAM, Python 3.12 Lambdas, API Gateway HTTP API, RDS PostgreSQL in a private VPC, Cognito, Amazon Location Service, ONNX image model |
| Civilian app | `Frontend-Civilian/penguinspotter` | Flutter (web + Android), flutter_map / OpenStreetMap |
| City staff app | `Frontend-City/penguincity` | Flutter web, marker clustering |
| Shared Flutter code | `packages/penguin_shared` | Theme, widgets, map setup, report status styles |
| Website hosting | `Hosting/` | S3 + CloudFront templates and publish scripts |

The sections below cover deployment and how each feature behaves.

## Report photos and bucket CORS

`GET /city/reports/{id}/photo` checks the CityStaff group and the caller's assigned
city before returning a five-minute S3 GET URL. The bucket stays private.

The photo bucket is external to the SAM stack. When deploying, review its existing
CORS rules and merge the rules in `Backend/s3-cors.json`, preserving any other
origins still in use. Applying a CORS configuration replaces the previous rules.
The configuration allows signed POST uploads from the civilian origins and photo reads from
the sites and localhost ports 5000 (civilian) and 5001 (city). Run Flutter with
`--web-port=5000` or `--web-port=5001`, respectively.
CORS permits browser access; it does not grant S3 permissions.
No bucket changes are applied automatically by the application.

## Upload security and request limits

New uploads use an S3 presigned POST policy with an exact temporary key, exact
declared image type, five-minute expiry, and a 1–10 MiB file-size condition enforced
by S3. Flutter also rejects files above 10 MiB before requesting a form.
`GET /upload` checks the JWT username has a civilian profile, consumes a quota, and
records a fifteen-minute ticket in PostgreSQL. Browsers can write only
`PenguinAlbum/Uploads/`; they cannot write the report-photo prefix.

`POST /reports` validates inputs and quotas, locks the upload ticket for the
authenticated owner, checks expiry and single use, and reads at most 10 MiB.
It writes a separate `PenguinAlbum/Potholes/` snapshot using `If-None-Match: *`,
then consumes the ticket. Only this server snapshot is validated and shown to
staff. Replaying a still-valid S3 form can change temporary bytes, but cannot
change the frozen report photo. Existing report-photo keys continue to work.
The validator rejects images above 20 million pixels or 10,000 pixels per side
before decoding pixels. No caller-supplied reporter identity is trusted.

If submission fails after the ticket was consumed, a retry needs a fresh upload;
Flutter clears the old upload key on failure and reuploads the selected photo.
This is single-use submission, not guaranteed request idempotency: after an
ambiguous network failure, check My Reports before resubmitting. The nightly job
deletes temporary objects older than 24 hours and prunes expired tickets and
quota rows. Report photos retain the existing report/orphan cleanup rules.

| Operation | Per account per minute | Per account per UTC day | Whole app per UTC day |
| --- | ---: | ---: | ---: |
| Upload form | 5 | 20 | 200 |
| Report submission | 3 | 20 | 200 |
| Route generation | 5 | 100 | 500 |

Quota windows use an atomic conditional UPSERT in the existing database, with
all windows committed or rolled back together. Concurrent Lambda instances share
these counters. Exhaustion returns 429 before signing uploads, geocoding,
validation, or routing work. A database failure fails closed with 503.
Limits count accepted attempts, including attempts that later fail. Daily windows
reset at midnight UTC. Global limits also constrain multiple-account abuse.
API Gateway adds default per-route rate/burst settings of 10/20; upload 1/3,
submission 1/2, routing 0.5/2, and signup cancellation 1/3. Gateway throttling is
best-effort protection, not a guaranteed cost cap. S3 forms remain reusable until
expiry and their request fees are not governed by API counters. No new AWS
service or fixed monthly infrastructure is introduced; extra S3 requests and
temporary storage still incur usage costs.

Deployment requires review and approval. Schema version 6 creates only the two
new tables/indexes; it does not drop existing tables. Deploy the backend, apply
the reviewed bucket CORS configuration, then immediately publish the civilian
and city builds. The CORS change replaces the old wildcard PUT-upload rule with
POST for the civilian origins; preserve unrelated rules if the external bucket
has acquired other consumers. Old open app tabs must reload because the upload
contract changes from PUT to POST. Old upload requests fail closed.

Before closing this work, smoke-test a normal browser upload/submission/photo
view, over-limit S3 rejection, another account's ticket, ticket reuse, preserved
snapshot after a temporary-object overwrite, and HTTP 429 responses against the
deployed PostgreSQL/S3 stack. The offline concurrency test uses SQLite's matching
UPSERT/RETURNING semantics and does not replace PostgreSQL integration testing.

## Custom API domain and shared certificate (#24)

Deploy `Backend/template.yaml` in **us-east-1**, using the existing `penguistics`
stack and `RootDomainName=penguistics.com` (the default). It requests one DNS-validated
certificate for `penguistics.com` and `*.penguistics.com` and maps
`https://api.penguistics.com` to the existing API's default stage.

The first deployment needs two manual DNS steps. Open Namecheap → Domain List →
Manage `penguistics.com` → Advanced DNS before starting.

1. Build and deploy from `Backend` using `sam build` and `sam deploy`. Review the
   change set. While CloudFormation waits on `SharedDomainCertificate`, open ACM
   in us-east-1 and find the pending certificate for `penguistics.com`.
2. Copy its DNS validation CNAME record into Namecheap. For Host, use the record
   name without the trailing `.penguistics.com`; for Value, use the full ACM
   validation hostname. Choose Automatic TTL. The root and wildcard normally
   share a validation record; add each distinct record ACM lists.
3. Leave the validation record in DNS for automatic certificate renewal. Once
   ACM reports Issued, CloudFormation can finish the domain and mapping.
4. From the stack outputs, copy `ApiDnsTarget`. Add a second Namecheap CNAME:
   Host `api`, Value the full `ApiDnsTarget` hostname, TTL Automatic. Do not use
   an `https://` prefix or a path. Replace a conflicting record for `api` only;
   preserve unrelated DNS records.
5. After DNS propagates, check `https://api.penguistics.com/health` for the health
   response. The `GeneratedApiBaseUrl` output continues to work during setup.

Run the city app from `Frontend-City/penguincity`:

```powershell
flutter run -d edge --web-port=5001 --dart-define=PEN_API=https://api.penguistics.com
```

Run the civilian app from `Frontend-Civilian/penguinspotter`:

```powershell
flutter run -d edge --web-port=5000 --dart-define=PEN_API=https://api.penguistics.com --dart-define=SIGNUP_CANCEL_URL=https://api.penguistics.com/signup/cancel
```

Restart Flutter fully when changing defines. Keep using the generated endpoint
until the custom domain's health check succeeds. Both endpoints reach the same API
and use the same Cognito accounts. Reuse `SharedCertificateArn` when implementing
the website hosting tickets. The certificate is retained on stack deletion because
other hosting stacks may depend on it; inventory retained certificates before
recreating the stack to avoid requesting duplicates. The API domain and mapping
are recreated with the API stack, so update the Namecheap `api` target after a
recreation. A permanent name does not preserve database data or Cognito accounts.

## City website hosting (#22)

`Hosting/city.yaml` creates a separate `penguistics-city` CloudFormation stack:
a private, encrypted S3 bucket and a CloudFront distribution at
`https://city.penguistics.com`. Only this distribution can read the bucket.
HTTP redirects to HTTPS, and 403/404 responses fall back to `index.html` for SPA
navigation. The public website serves the login screen; Cognito and API city
authorization still protect report data.

Deploy in this order, after reviewing and approving the AWS changes:

1. Deploy the backend's CORS update using the existing SAM build/deploy workflow
   from `Backend`. Allowed origins are the city and civilian sites (including
   `www`) and local development ports 5000 and 5001. Random Flutter ports are no
   longer allowed. CORS is a browser rule, not a replacement for authentication.
2. From the repository root, read the existing certificate and deploy hosting:

   ```powershell
   $certificateArn = aws cloudformation describe-stacks --stack-name penguistics --region us-east-1 --query "Stacks[0].Outputs[?OutputKey=='SharedCertificateArn'].OutputValue" --output text
   aws cloudformation deploy --template-file Hosting/city.yaml --stack-name penguistics-city --region us-east-1 --parameter-overrides "CertificateArn=$certificateArn"
   ```

3. Read the hosting outputs:

   ```powershell
   aws cloudformation describe-stacks --stack-name penguistics-city --region us-east-1 --query "Stacks[0].Outputs" --output table
   ```

4. Build the city app from its directory, using the permanent API address:

   ```powershell
   cd Frontend-City/penguincity
   flutter build web --release --dart-define=PEN_API=https://api.penguistics.com
   ```

5. From that same app directory, upload to the `CityBucketName` output and
   invalidate the `CityDistributionId` output. Replace the placeholders with
   the output values:

   ```powershell
   powershell -File ../../Hosting/publish-city.ps1 -BucketName <CityBucketName> -DistributionId <CityDistributionId>
   ```

   Check each command succeeds before continuing. Uploads keep previous assets
   so an already-open browser can finish loading its version. `no-cache` asks
   browsers and CloudFront to revalidate assets; invalidation clears existing
   cached responses. The script uploads JavaScript modules (`.mjs`) with
   `application/javascript` and WebAssembly (`.wasm`) with `application/wasm`.
   This prevents browser MIME errors that can leave Amplify login loading.
   Repeat the build and publishing script for subsequent releases.
6. In Namecheap Advanced DNS, add CNAME Host `city`, Value the full `CityDnsTarget`
   CloudFront hostname, TTL Automatic. Use no `https://` prefix or path. Preserve
   the existing `api` and certificate-validation records.
7. Once the distribution is deployed and DNS propagates, open
   `https://city.penguistics.com` in Edge. Verify staff login, map, report details,
   photo loading, and status actions. Refresh the page to confirm routing works.
   Direct unauthenticated requests to the S3 bucket should return 403.

The hosting bucket is retained on stack deletion to protect app artifacts; remove
it separately if no longer needed. The distribution is deleted with the hosting
stack. Deleting the backend still removes its API and accounts, so the website
cannot function until those are restored. Use the existing shared certificate;
do not request another one for the city site.

## Civilian website hosting (#23)

`Hosting/civilian.yaml` deploys the independent `penguistics-civilian` stack.
It uses the same private S3, CloudFront Origin Access Control, HTTPS, and SPA
fallback setup as the city app. One distribution serves both `penguistics.com`
and `www.penguistics.com`, using the existing root/wildcard certificate in
us-east-1. Both names serve the app directly; there is no redirect between them.
Browser login sessions are separate for each origin.

After approval, deploy from the repository root:

```powershell
$certificateArn = aws cloudformation describe-stacks --stack-name penguistics --region us-east-1 --query "Stacks[0].Outputs[?OutputKey=='SharedCertificateArn'].OutputValue" --output text
aws cloudformation deploy --template-file Hosting/civilian.yaml --stack-name penguistics-civilian --region us-east-1 --parameter-overrides "CertificateArn=$certificateArn"
aws cloudformation describe-stacks --stack-name penguistics-civilian --region us-east-1 --query "Stacks[0].Outputs" --output table
```

Build from `Frontend-Civilian/penguinspotter` with both required defines:

```powershell
flutter build web --release --dart-define=PEN_API=https://api.penguistics.com --dart-define=SIGNUP_CANCEL_URL=https://api.penguistics.com/signup/cancel
```

From that same app directory, substitute `CivilianBucketName` and
`CivilianDistributionId` from the stack outputs:

```powershell
powershell -File ../../Hosting/publish-civilian.ps1 -BucketName <CivilianBucketName> -DistributionId <CivilianDistributionId>
```

The script performs S3 sync, explicitly uploads `.mjs` as JavaScript and `.wasm`
as WebAssembly, and invalidates CloudFront. This includes the Amplify worker MIME
fix discovered during city hosting. It preserves old assets and uses `no-cache`
for revalidation. Repeat build and publish for subsequent releases.

In Namecheap Advanced DNS, use the `CivilianDnsTarget` output as the Value for:

| Type | Host | Value | TTL |
| --- | --- | --- | --- |
| ALIAS Record | @ | CivilianDnsTarget hostname | Automatic |
| CNAME Record | www | CivilianDnsTarget hostname | Automatic |

Use hostnames without `https://` or a path. Inspect existing root/www records and
replace conflicting parking, redirect, A, AAAA, ALIAS, or CNAME records only;
preserve MX/TXT email records and the `api`, `city`, and ACM validation records.
If an existing root website is in use, coordinate its replacement before saving.

Both HTTPS origins are already in API CORS and the photo bucket's read rules.
After DNS propagation, test root and www in Edge, then test on a phone browser:
sign up and email confirmation, login, location permission, choosing/taking a
photo, report submission, My Reports, and page refresh. Verify uploads and
sign-up cancellation reach the permanent API. Direct unsigned S3 access must
remain blocked. Report status refresh on the civilian map is tracked separately
in #28.

As with city hosting, the artifact bucket is retained on stack deletion, while
the distribution is deleted. Phone and native builds continue using the same
application source; these resources host only the web build.

## Repair route planner (#25 / #26)

The city home screen's route icon opens a separate planning page. Select confirmed
or active reports as repair stops (in the list or by tapping their pins), then set
the starting point separately (#30): use **Use as starting point** on a report row,
**Choose start on map** (then tap the map or a pin), or **Use map center as start**.
Outside choose mode, plain map taps never move the start. The start shows as an
orange flag with its report title or "Map location", and can be cleared. Starting
at a report doesn't make it a stop; if it is also selected, it is visited once,
normally first. Choose dated departures in the device's timezone. The initial
departure is one hour ahead.
Generating compares independently optimized driving routes and recommends the
shortest successful estimate. An unavailable candidate is shown explicitly and
excluded from the recommendation. Changing planning inputs removes old results.
The plan ends at its final repair; arrivals and finish exclude repairs and breaks.
Planning never updates report statuses.

`POST /city/routes` uses the existing Cognito authorizer and staff/city checks.
Example request (replace the IDs and dates with eligible, future values):

```json
{
  "reportIds": ["11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"],
  "start": {"lat": 40.76, "long": -111.89},
  "departures": ["2026-11-24T09:00:00-07:00", "2026-11-24T10:00:00-07:00"]
}
```

Limits: 2–10 unique reports, 1–3 unique departure instants in the next seven days,
finite WGS84 coordinates, a conservative 200 km bounding-box diagonal, and a
100 km input-order distance bound (using 111.32 km per angular degree as an upper
bound). This deliberately restricts the pilot to local plans within the provider's
documented optimization limits; it can reject some longer plans that would fit
after reordering. See <https://docs.aws.amazon.com/location/latest/developerguide/routes-quota-usage.html>.
Completed, dismissed, missing, and other-city reports return the same 404.
Coordinates for stops come from the database, never caller-supplied stop data.
The private `CityRoutesFunction` invokes `RouteWorkerFunction`, which runs outside
the VPC and has only the two Location routing permissions on the regional default
provider. No NAT gateway, public worker endpoint, or client-side provider key is
introduced. SDK retries are disabled; three candidates run concurrently with
bounded connect/read timeouts. Each candidate makes one `OptimizeWaypoints` call
without a fixed destination, then one `CalculateRoutes` call through the returned
order, ending at the last report. Maximum six Location requests per generation.
No routes are cached or stored.

Response: `candidates`, `recommendedIndex`, `comparisonComplete`, `basis`,
`excludesRepairTime`, `returnsToStart`, `generatedAt`, and `advisories`.
Successful candidates contain UTC departure/finish, duration in seconds, distance
in metres, ordered stops with driving-arrival times, and a list of road-geometry
lines in `[longitude, latitude]` order. Failed candidates contain their departure
and an error. Failure of all candidates returns 503. The recommendation covers
only successful candidates and is an estimate, not a guarantee of a global optimum.

UDOT integration uses the published events and current road-weather feeds:
<https://www.udottraffic.utah.gov/help/endpoint/event> and
<https://www.udottraffic.utah.gov/help/endpoint/roadconditions>.
Each successful candidate includes its own `advisories` object, so switching
departures also switches relevant work windows. The top-level object remains
the recommended candidate's advisories for compatibility. Notices are proximity
matches within 500 m of route segments, not confirmed impacts on a repair site.
Work windows are filtered against driving departure/finish; recurring hours are
left for staff to verify in the notice. Incidents and road-weather conditions
are clearly labeled current observations, never predictions for future departures.
This implementation does not call the separate weather-forecast endpoint.

The private `UdotAdvisoryFunction` reads `${StackName}/udot` from Secrets Manager.
Create/update that secret using a protected local input or SDK; never put the
value in parameters, Flutter, source, logs, or a browser request. Only the
advisory Lambda can read it. The key adds the standard Secrets Manager storage
charge (about $0.40/month) and small request usage; Lambda/cache storage are
usage-based. The UDOT API documentation states ten calls per sixty seconds;
no separate API subscription price is published on that page:
<https://www.udottraffic.utah.gov/developers/doc>.
Follow any terms supplied with the approved key when operating beyond this pilot.

The Lambda has concurrency one and uses a single private S3 object at
`PenguinSystem/Udot/current.json` to retain public feed data and a durable
last-attempt marker. The marker is written before calling UDOT, allowing at
most two feed requests per minute across warm/cold starts, including failures.
Requests use short timeouts and bounded response sizes; cache/storage failure
prevents external refresh rather than bypassing the rate gate. No credentials
or credential-bearing URLs are stored in the cache or advisory responses.

The UI displays source, source-update and fetch times, type, description, road,
work window, recurring-schedule note, and proximity disclaimer. Available,
no-published-nearby, partial, stale, unavailable, and outside-Utah states are
explicit. Observation freshness is flagged after one hour for weather or one
day for events; cached data older than five minutes is also flagged. A missing
source timestamp is treated as unknown/stale. Truncation and unlocatable records
degrade availability. Local-street coverage is not guaranteed. No notices never
means an area is safe or disruption-free. An advisory failure leaves driving
routes usable. Offline tests cover matching, windows, staleness, deduplication,
provider failures, credential redaction, and the persistent refresh gate.

November 22, 2026 us-east-1 catalog prices: Advanced waypoint optimization
$1.50/1,000 requests; Core route calculation $0.50/1,000. A three-departure plan
would therefore cost about $0.006 in Location usage if those tiers apply. Confirm
the actual `PricingBucket` in an approved smoke test before load testing; additional
features or provider limits can change the tier. Pricing categories:
<https://docs.aws.amazon.com/location/latest/developerguide/routes-pricing.html>.

Local checks:

```powershell
python -m unittest discover -s Backend/tests
sam validate --lint --template-file Backend/template.yaml
```

From `Frontend-City/penguincity`, run `flutter analyze` and `flutter test`.
Deployment is separate: review the backend change set for the two new Lambdas,
their roles, and the authenticated route; then build/publish the city app using
the existing scripts. Before closing the tickets, smoke-test a real open route
and departure comparison in Edge, verify regional permissions and provider
geometry/arrival behavior, and review real advisory matches and freshness.

## Report statuses and remote-report review

| Status | Civilian label | Meaning |
| --- | --- | --- |
| `PENDING` | Checking | Saved; the image model hasn't scored the photo yet |
| `UNVERIFIED` | Awaiting city review | A map-placed (REMOTE) report whose photo passed; staff must confirm it |
| `CONFIRMED` | Confirmed | Ready to schedule |
| `ACTIVE` | Being repaired | A crew is working on it |
| `COMPLETED` | Fixed | Repaired |
| `REJECTED` | Not confirmed | The model found no road damage; deleted by cleanup after 3 days |
| `DISMISSED` | Closed by the city | Closed without a repair; kept |

An **ONSITE** report ("I'm here", the device's location) goes straight to `CONFIRMED`
when the photo passes. A **REMOTE** report ("Somewhere else", a pin placed on the
map within 12 km of the device) goes to `UNVERIFIED` instead, because the photo can
show real damage while the hand-placed pin is in the wrong spot. This includes
on-site reports whose pin was adjusted through the "Check pin" prompt.

Staff open the report in the city app, check the photo and location, and choose
**Confirm damage is there** (`UNVERIFIED → CONFIRMED`) or **Dismiss**. The server
enforces the order: `ACTIVE` only accepts `CONFIRMED`, so an unverified report can't
be repaired or routed until someone confirms it. All transitions:

| To | Allowed from |
| --- | --- |
| `CONFIRMED` | `UNVERIFIED` |
| `ACTIVE` | `CONFIRMED` |
| `COMPLETED` | `ACTIVE` |
| `DISMISSED` | `UNVERIFIED`, `CONFIRMED`, `ACTIVE` |

Anything else returns 409. Schema v7 added `UNVERIFIED`; reports confirmed before
v7 were left as they were.

## Civilian location accuracy (#29)

Websites can't choose GPS: the browser and OS pick the source, and most laptops
estimate location from Wi-Fi or IP address, often first with a rough estimate.
The app therefore:

- Keeps listening after the first fix for up to 60 s (or until within 30 m) and
  shows only *more accurate* fixes; the status line says "Improving accuracy…".
- Zooms by accuracy: ≤100 m → 17, ≤500 m → 16, ≤1.5 km → 15, otherwise 14. The
  camera follows better fixes until the user pans or zooms; recenter resumes it.
- Asks the user to **Check pin** before submitting an on-site report rougher than
  100 m. Checking the pin makes it a REMOTE report (see above).

Research notes and the manual test checklist are on issue #29.

## Creating city staff accounts

City staff can't sign up in an app. An admin creates each account by invoking `CreateStaffFunction`
(its name is the `CreateStaffFunctionName` stack output). It creates the Cognito user, adds it to the
`CityStaff` group, and saves the city the account works for.

1. Write the account details to a file, e.g. `staff.json`:

   ```json
   {
     "username": "jdoe-slc",
     "email": "jdoe@example.gov",
     "firstname": "Jane",
     "lastname": "Doe",
     "city": "Salt Lake City",
     "state": "UT"
   }
   ```

   - `city` must be spelled the way it appears on a map ("Salt Lake City", not "SLC"), because it is
     matched against the city each report's coordinates are in. Capitalization and extra spaces don't matter.
   - `state` can be a US state name or abbreviation ("Utah" or "UT").
   - Optional: `"send_email": false` skips the email with the temporary password.

2. Invoke the function:

   ```powershell
   aws lambda invoke --function-name <CreateStaffFunctionName> --payload fileb://staff.json out.json
   Get-Content out.json
   ```

   Success looks like `{"created": true, ...}`. A failure returns `{"created": false, "error": "..."}`
   and keeps nothing.

3. Cognito emails the person a temporary password. On their first login to the city app, they must
   choose a new password.

## Recreating the backend stack

Deleting and recreating `penguistics` gives a fresh start, but **permanently deletes
all reports and every Cognito account**, civilian and staff. Database backups are
off, so CloudFormation's final snapshot is the only copy until you delete it.
Photos in the external bucket are kept and later swept as orphans. The two hosting
stacks, the retained certificate, and the `penguistics/udot` secret are unaffected.

1. Before deleting, note the staff accounts (`aws cognito-idp list-users-in-group
   --group-name CityStaff ...`) and the details needed to recreate them.
2. Delete: `aws cloudformation delete-stack --stack-name penguistics`. Expect 20–60
   minutes; the VPC Lambdas' network interfaces and the RDS final snapshot are slow.
3. Recreate from `Backend`: `sam build`, then `sam deploy`. A new certificate is
   requested and validates automatically from the existing ACM validation CNAME.
4. From the new stack outputs, copy `UserPoolId` and `UserPoolClientId` into
   **both** `lib/amplifyconfiguration.dart` files, then rebuild and publish both sites.
5. In Namecheap, update only the `api` CNAME to the new `ApiDnsTarget`. **Don't edit
   the `_…` record** (the ACM validation CNAME, value ending `acm-validations.aws.`);
   it must stay for certificate renewal.
6. Recreate staff accounts (see above) and check `https://api.penguistics.com/health`.
7. Decide whether to keep or delete the final snapshot (`aws rds describe-db-snapshots`).

If a delete ever stalls on `DatabaseInitializer` (`DELETE_IN_PROGRESS` for many
minutes), the init Lambda couldn't reach CloudFormation's response URL. The template
now depends on the subnet route-table associations to prevent this. If it happens
anyway, the Lambda's CloudWatch log contains the Delete event: send its
`ResponseURL` a `SUCCESS` body (`Status`, `PhysicalResourceId`, `StackId`,
`RequestId`, `LogicalResourceId`) with an HTTP PUT and an empty `Content-Type`
(e.g. `curl.exe -X PUT -H "Content-Type:" --data-binary @body.json "<url>"`).
The URL expires two hours after the event.
