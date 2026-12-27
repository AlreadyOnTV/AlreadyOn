# TV pairing networks

Owners can restrict which devices can discover the server and start a new TV PIN session. This covers Android phones and TVs as well as the Apple clients in development.

## Configure the server

Open **Server Settings** and find **TV Pairing Networks**. Leave private networks enabled for the existing behavior, or choose the restricted option, enter each approved network in CIDR notation and choose **Add Subnet** or press Enter after each one. Choose **Save Changes** when the list is complete. If text is still in the field, add it or clear it before saving. To allow devices on two routed household networks, enter these separately.

- `192.168.50.0/24`
- `192.168.60.0/24`

A device at `192.168.60.42` can pair. A guest at `192.168.70.42` cannot. Set a 6–12 digit TV pairing PIN in the WebUI for each account that needs pairing. Different accounts may set the same PIN and sign in with their own usernames. Profile PINs are separate.

Use [manual server entry](SERVER_CONNECTION.md) across subnets. Approval does not configure routing, discovery broadcasts or firewall rules. The server checks the direct HTTPS peer address. Address translation can hide the original subnet. Forwarded requests are rejected. An IPv6 connection needs an approved IPv6 network even when the device also has an approved IPv4 address.

Changing the policy affects new pairing immediately. To remove an existing session, revoke it separately. The setting does not restrict normal password login, media requests or access to LAN certificate information.

## API and upgrades

Existing and new installations default to `private`, accepting direct private, loopback and link-local peers. Owner-only GET and PUT on `/api/settings/server` expose these fields.

```json
{
  "tvPairingNetworkMode": "allowlist",
  "tvPairingAllowedSubnets": ["192.168.50.0/24", "192.168.60.0/24"]
}
```

Omitted fields retain their values. The server normalizes network addresses and removes duplicates. Restricted mode requires a nonempty list wholly within IPv4 private space or IPv6 `fc00::/7`. A public prefix, default route or invalid CIDR fails validation. Loopback and link-local peers are excluded in restricted mode.

Both GET `/api/tv/server` and POST `/api/auth/tv-login` reject unapproved peers with HTTP 403. An unreadable policy cannot grant access. Keep the [API specification](../api/openapi.yaml) and synthetic policy tests in sync.
