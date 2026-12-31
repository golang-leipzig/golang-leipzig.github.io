# README

## Overview

This is a developer oriented user group platform, where people can organize,
join, run and document user group meetings. Working title: mightygoto, with
domain mightygoto.com.

The platform is API first, and the first client is a command line application.
The web part will be read only rendering of events, etc.

The API and CLI first approach allows us to use an agent to manage and organize
the meetup. Our interface is an agent that can interact with the CLI.

We follow a model similar to meetup.com. At the same time we want to keep it
lightweight and simple.

There is a user account, tied to an email, everything else is optional
information. We can get rid of account data by just requiring and email
address. We mail the user a one-time passcode to login and keep the session
open until logout or at most 24 hours.

Each user can create user groups or meetups. For each meetup we can add events.
Each event has a date, time, location, description. People singal interest by
joining a meetup. That way they get an email informing about new events.

People can un-RSVP. The event can have photos attached, and it can be a local,
online or hybrid event. All that a hybrid or online event needs is a link to a
videoconferencing site, which can be freely chosen.

Each meetup has a description and a list of members. So beside the email, each
user will need a nickname or plain name, if they choose a plain name.

Events can be rated and users can give feedback, in text, or with a score, as
they wish. Feedback is optional. Organizers of the meetup have limited means to
change the feedback, it serves as a signal to new users.

But there is a way to report or ask for adjustment or clarification, if the
feedback looks weird and may involve account abuse, etc.

The CLI shows upcoming events, past events, any description, link to photo collections, which can be viewed in the browser.

The web application, in the first iteration is just a rendering of the data.
That we can keep the hosting costs low, e.g. we just render out html and serve
a mostly static site. We also reduce the attack surface.

The web site follows a simple, clean, functional design, but it allows for the
organizers to customize the appeareance as well (within bounds: add logo, maybe
choose between a few themes, etc).

## Implementation

We use Go on the server and on the client side. That way we can support most
platforms with a native binary for the CLI.

## TODO:

1. Create a design document

Turn this description into a DESIGN document for mightygoto. This will be a
production application, with minimal running cost that can be offered for free
(and we can have a paid model for some extra features, e.g. if we offer
automatic location booking for seminars, workshops, e.g. where people use the
platform in a business context).

2. DESIGN Review

This design document will be reviewed by a human.

3. PLAN

Based on the DESIGN document, create milestones and detailed implementation PLAN.

4. PLAN Review

A human will review the plan.


