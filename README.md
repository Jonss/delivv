# Delivv

![delivv logo](docs/images/lviv.png "Delivv"){width=80px height=80px}


delivv sends your email the honest way. It looks up where the message should go, opens a connection to that server, and has the exchange itself instead of handing it to a middleman. Then it keeps the record: what it asked, what the server replied, how long the reply took, and what a long pause usually means.

## When not to use delivv

Don't use delivv if the mail simply has to arrive. Getting into inboxes at scale is bought with years of IP reputation, warmed address pools, and somebody awake at three in the morning when a provider starts refusing you. That is a service, and [Resend](https://resend.com), [Postmark](https://www.postmarkapp.com) and [AWS SES](https://aws.amazon.com/ses/) sell it well. Use delivv when you want to see what those services are doing on your behalf, and why a message you never got back was quietly dropped somewhere along the way.

## Configuration

### Transcript retention (TODO)

