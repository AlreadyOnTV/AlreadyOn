"""Read and verify App Store Connect builds and assign a processed internal pair."""
import base64
import json
import re
import subprocess
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


API = 'https://api.appstoreconnect.apple.com'
GROUP = 'AlreadyOn Internal Testers'
READY_STATES = ('READY_FOR_BETA_TESTING', 'IN_BETA_TESTING')
PLATFORM_FILTER = 'IOS,TV_OS'


def build_serial(value):
    if not re.fullmatch(r'[0-9]{1,4}(?:\.[0-9]{1,2}){0,2}', value):
        raise ValueError(f'Unsupported App Store Connect build number {value!r}')
    major, minor, patch = [int(piece) for piece in (value + '.0.0').split('.')[:3]]
    return major * 10000 + minor * 100 + patch


def next_build_number(latest_serial, now):
    # The 10-second UTC floor moves forward even if a prior upload is not
    # visible yet. App Store Connect also supplies a ceiling across both platforms.
    floor = int(now - 1577836800) // 10
    serial = max(floor, latest_serial + 1)
    # Apple treats a trailing zero as optional. Use an unambiguous lookup value.
    if serial % 100 == 0:
        serial += 1
    if not 10000 <= serial <= 99999999:
        raise ValueError('Apple build number exceeds the supported range')
    major, rest = divmod(serial, 10000)
    minor, patch = divmod(rest, 100)
    return f'{major}.{minor}.{patch}'


def greatest_marketing(versions):
    values = []
    for version in versions:
        if not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', version):
            raise ValueError(f'Unsupported App Store Connect marketing version {version!r}')
        values.append(tuple(int(part) for part in (version + '.0.0').split('.')[:3]))
    return '.'.join(str(part) for part in max(values))


def jwt_segment(value):
    return base64.urlsafe_b64encode(value).rstrip(b'=')


def raw_es256(signature):
    """Convert OpenSSL's ASN.1 sequence of two integers to the JWT R || S format."""
    if len(signature) < 8 or signature[:2] != bytes((0x30, len(signature) - 2)):
        raise ValueError('Expected a P-256 signature from the App Store Connect key')
    offset = 2
    values = []
    for _ in range(2):
        tag, size = signature[offset:offset + 2]
        value = signature[offset + 2:offset + 2 + size].lstrip(b'\0')
        if tag != 0x02 or not 0 < len(value) <= 32:
            raise ValueError('Expected two P-256 signature integers')
        values.append(value.rjust(32, b'\0'))
        offset += 2 + size
    if offset != len(signature):
        raise ValueError('Unexpected length of the App Store Connect signature')
    return b''.join(values)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *_args, **_kwargs):
        return None


class Connect:
    def __init__(self, key_path, key_id, issuer):
        self.key_path = key_path
        self.key_id = key_id
        self.issuer = issuer
        self.opener = build_opener(NoRedirect())

    def token(self):
        issued = int(time.time())
        header = {'alg': 'ES256', 'kid': self.key_id, 'typ': 'JWT'}
        payload = {'iss': self.issuer, 'iat': issued, 'exp': issued + 300, 'aud': 'appstoreconnect-v1'}
        data = b'.'.join(jwt_segment(json.dumps(element).encode()) for element in (header, payload))
        signed = subprocess.run(['openssl', 'dgst', '-sha256', '-sign', self.key_path],
                                input=data, stdout=subprocess.PIPE, check=True).stdout
        return (data + b'.' + jwt_segment(raw_es256(signed))).decode()

    def request(self, path, query=None, body=None, method=None):
        url = urljoin(API, path)
        if urlsplit(url).netloc != urlsplit(API).netloc or urlsplit(url).scheme != 'https':
            raise ValueError('App Store Connect pagination left the expected API origin')
        if query:
            url += '?' + urlencode(query)
        request = Request(url, method=method, data=None if body is None else json.dumps(body).encode(),
                          headers={'Authorization': 'Bearer ' + self.token(), 'Content-Type': 'application/json'})
        for attempt in range(3):
            try:
                with self.opener.open(request, timeout=20) as response:
                    return None if response.status == 204 else json.load(response)
            except HTTPError as error:
                if body is not None or error.code not in (429, 500, 502, 503, 504) or attempt == 2:
                    try:
                        codes = ', '.join(item['code'] for item in json.load(error)['errors'])
                    except (KeyError, ValueError, TypeError):
                        codes = 'unavailable'
                    raise RuntimeError(f'App Store Connect returned HTTP {error.code} ({codes})') from None
            except (TimeoutError, URLError):
                if body is not None or attempt == 2:
                    raise RuntimeError('App Store Connect request did not complete') from None
            time.sleep(5 * (attempt + 1))

    def pages(self, path, query):
        seen = set()
        while path:
            if path in seen:
                raise ValueError('App Store Connect returned a pagination loop')
            seen.add(path)
            page = self.request(path, query)
            yield page
            path = page.get('links', {}).get('next')
            query = {}

    def resources(self, path, **query):
        for page in self.pages(path, query):
            yield from page['data']

    def locate_app(self, bundle):
        apps = [app for app in self.resources('/v1/apps', **{'filter[bundleId]': bundle})
                if app['attributes']['bundleId'] == bundle]
        if len(apps) != 1:
            raise ValueError('An exact App Store Connect app record for the bundle ID is required')
        return apps[0]['id']

    def locate_group(self, app):
        groups = list(self.resources(f'/v1/apps/{app}/betaGroups'))
        matches = [group for group in groups if group['attributes']['name'] == GROUP]
        if len(matches) != 1:
            raise ValueError(f'Create the single TestFlight group {GROUP!r} in App Store Connect')
        group = matches[0]
        attrs = group['attributes']
        if (attrs['isInternalGroup'] is not True or attrs['publicLinkEnabled']
                or attrs['hasAccessToAllBuilds'] is not False):
            raise ValueError(f'{GROUP!r} must be internal with automatic distribution disabled')
        for other in groups:
            other_attrs = other['attributes']
            if other_attrs['isInternalGroup'] and other_attrs['hasAccessToAllBuilds']:
                testers = self.resources(f"/v1/betaGroups/{other['id']}/relationships/betaTesters", limit=1)
                if next(testers, None) is not None:
                    raise ValueError('Remove testers from automatically distributed groups before uploading')
        return group['id']

    def latest_build_serial(self, app):
        builds = self.resources('/v1/builds', **{'filter[app]': app, 'fields[builds]': 'version',
                                                'filter[preReleaseVersion.platform]': PLATFORM_FILTER, 'limit': 200})
        uploads = self.resources(f'/v1/apps/{app}/buildUploads',
                                 **{'fields[buildUploads]': 'cfBundleVersion', 'filter[platform]': PLATFORM_FILTER,
                                    'limit': 200})
        versions = [build['attributes']['version'] for build in builds]
        versions.extend(upload['attributes']['cfBundleVersion'] for upload in uploads)
        return max((build_serial(version) for version in versions), default=0)

    def marketing_version(self, app, intended):
        trains = self.resources('/v1/preReleaseVersions', **{
            'filter[app]': app, 'filter[platform]': PLATFORM_FILTER,
            'fields[preReleaseVersions]': 'version', 'limit': 200,
        })
        uploads = self.resources(f'/v1/apps/{app}/buildUploads', **{
            'filter[platform]': PLATFORM_FILTER, 'fields[buildUploads]': 'cfBundleShortVersionString', 'limit': 200,
        })
        return greatest_marketing([intended, *(train['attributes']['version'] for train in trains),
                                   *(upload['attributes']['cfBundleShortVersionString'] for upload in uploads)])

    def processed_build(self, app, platform, marketing, build):
        query = {'filter[app]': app, 'filter[preReleaseVersion.platform]': platform,
                 'filter[preReleaseVersion.version]': marketing, 'filter[version]': build}
        candidates = list(self.resources('/v1/builds', **query))
        if len(candidates) > 1:
            raise RuntimeError(f'Multiple App Store Connect builds matched {platform} {marketing} ({build})')
        if not candidates:
            uploads = self.resources(f'/v1/apps/{app}/buildUploads', **{
                'filter[platform]': platform, 'filter[cfBundleShortVersionString]': marketing,
                'filter[cfBundleVersion]': build,
            })
            for upload in uploads:
                state = upload['attributes'].get('state') or {}
                if state.get('state') == 'FAILED':
                    raise RuntimeError(f'App Store Connect rejected the {platform} upload')
            return None
        candidate = candidates[0]
        attrs = candidate['attributes']
        status = attrs['processingState']
        if status == 'PROCESSING':
            return None
        if status != 'VALID' or attrs['buildAudienceType'] != 'INTERNAL_ONLY' or attrs['expired'] is not False:
            raise RuntimeError(f'{platform} did not process as a valid internal-only build ({status})')
        beta = self.request(f"/v1/builds/{candidate['id']}/buildBetaDetail")
        state = beta['data']['attributes']['internalBuildState']
        if state in ('PROCESSING', 'IN_EXPORT_COMPLIANCE_REVIEW'):
            return None
        if state not in READY_STATES:
            raise RuntimeError(f'{platform} is not ready for internal TestFlight ({state})')
        return candidate['id']

    def wait_for_pair(self, app, platforms, marketing, build, timeout=45 * 60):
        deadline = time.monotonic() + timeout
        ready = {}
        while time.monotonic() < deadline:
            for platform in platforms:
                if platform not in ready:
                    identifier = self.processed_build(app, platform, marketing, build)
                    if identifier is not None:
                        print(f'{platform} {marketing} ({build}) processed as internal only.', flush=True)
                        ready[platform] = identifier
            if len(ready) == len(platforms):
                return list(ready.values())
            time.sleep(30)
        raise RuntimeError('Timed out waiting for both builds. Inspect their processing in App Store Connect')

    def stable_pair(self, app, notes):
        pairs = {}
        query = {'filter[app]': app, 'filter[expired]': 'false', 'filter[processingState]': 'VALID',
                 'filter[buildAudienceType]': 'INTERNAL_ONLY', 'filter[preReleaseVersion.platform]': PLATFORM_FILTER,
                 'fields[builds]': 'version,betaBuildLocalizations,preReleaseVersion',
                 'fields[preReleaseVersions]': 'version,platform', 'fields[betaBuildLocalizations]': 'locale,whatsNew',
                 'include': 'preReleaseVersion,betaBuildLocalizations', 'limit': 100}
        for page in self.pages('/v1/builds', query):
            included = {(item['type'], item['id']): item['attributes'] for item in page.get('included', [])}
            for entry in page['data']:
                relations = entry['relationships']
                localizations = relations.get('betaBuildLocalizations', {}).get('data') or []
                if not any(included[item['type'], item['id']] == {'locale': 'en-US', 'whatsNew': notes}
                           for item in localizations):
                    continue
                train = relations['preReleaseVersion']['data']
                attributes = included[train['type'], train['id']]
                key = attributes['version'], entry['attributes']['version']
                pairs.setdefault(key, {})[attributes['platform']] = entry['id']
        for (marketing, build), platforms in sorted(pairs.items(), key=lambda item: build_serial(item[0][1]),
                                                    reverse=True):
            if set(platforms) == {'IOS', 'TV_OS'}:
                confirmed = [self.processed_build(app, platform, marketing, build) for platform in platforms]
                if confirmed == list(platforms.values()):
                    return marketing, build, confirmed
        return None

    def write_notes(self, build, notes):
        matches = [entry for entry in self.resources(f'/v1/builds/{build}/betaBuildLocalizations')
                   if entry['attributes']['locale'] == 'en-US']
        attributes = {'locale': 'en-US', 'whatsNew': notes}
        if matches:
            localization_id = matches[0]['id']
            if matches[0]['attributes']['whatsNew'] != notes:
                self.request(f'/v1/betaBuildLocalizations/{localization_id}', method='PATCH', body={
                    'data': {'type': 'betaBuildLocalizations', 'id': localization_id,
                             'attributes': {'whatsNew': notes}},
                })
        else:
            self.request('/v1/betaBuildLocalizations', body={
                'data': {'type': 'betaBuildLocalizations', 'attributes': attributes, 'relationships': {
                    'build': {'data': {'type': 'builds', 'id': build}},
                }},
            })

    def assign_pair(self, group, builds):
        if len(set(builds)) != 2:
            raise ValueError('Exactly two distinct processed builds must be assigned together')
        endpoint = f'/v1/betaGroups/{group}/relationships/builds'
        assigned = {item['id'] for item in self.resources(endpoint, limit=200)}
        additions = [{'type': 'builds', 'id': build} for build in builds if build not in assigned]
        if not additions:
            return
        self.request(endpoint, body={'data': additions})
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            assigned = {item['id'] for item in self.resources(endpoint, limit=200)}
            if all(build in assigned for build in builds):
                return
            time.sleep(10)
        raise RuntimeError('App Store Connect did not confirm both builds in the internal group')
